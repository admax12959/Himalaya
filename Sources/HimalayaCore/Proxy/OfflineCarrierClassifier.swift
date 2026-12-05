import Foundation
import Darwin

/// Address classification scope used by fail-closed traceroute target gating and hop diagnostics.
public enum IPAddressScope: String, CaseIterable, Codable, Sendable, Equatable, Hashable {
    case publicRoutable
    case loopback
    case rfc1918
    case cgnat
    case fakeIP
    case linkLocal
    case uniqueLocalIPv6
    case unspecified
    case multicastOrReserved
    case invalid

    public var isPublicRoutable: Bool {
        self == .publicRoutable
    }

    public var isPrivateOrFakeIP: Bool {
        switch self {
        case .publicRoutable, .invalid:
            return false
        case .loopback, .rfc1918, .cgnat, .fakeIP, .linkLocal, .uniqueLocalIPv6, .unspecified, .multicastOrReserved:
            return true
        }
    }
}

/// Canonical validated IP literal parsed strictly via POSIX `inet_pton` + `inet_ntop`.
public enum CanonicalIPLiteral: Sendable, Equatable, Hashable {
    case v4(canonical: String, hostOrderValue: UInt32)
    case v6(canonical: String, bytes: [UInt8])

    public var canonicalString: String {
        switch self {
        case .v4(let canonical, _), .v6(let canonical, _):
            return canonical
        }
    }

    public var isIPv6: Bool {
        if case .v6 = self { return true }
        return false
    }
}

/// Fail-closed gate verdict for traceroute target resolution and validation.
public enum TraceTargetGateResult: Sendable, Equatable, Hashable {
    case allowed(canonicalIP: String, isIPv6: Bool)
    case blocked(scope: IPAddressScope)
}

/// Zero-network offline carrier & backbone recognition categories.
public enum CarrierLineKind: String, CaseIterable, Codable, Sendable, Equatable, Hashable {
    case cn2GIA = "CN2 GIA"
    case cu9929 = "9929"
    case cmin2 = "CMIN2"
    case ct163 = "163"
    case cu4837 = "4837"
    case cmi = "CMI"
    case ntt = "NTT"
    case arelion = "Arelion"
    case cogent = "Cogent"
    case lumen = "Lumen"
    case he = "HE"
    case cloudflare = "Cloudflare"

    public var canonicalASN: String {
        switch self {
        case .cn2GIA: return "AS4809"
        case .cu9929: return "AS9929"
        case .cmin2: return "AS58807"
        case .ct163: return "AS4134"
        case .cu4837: return "AS4837"
        case .cmi: return "AS58453"
        case .ntt: return "AS2914"
        case .arelion: return "AS1299"
        case .cogent: return "AS174"
        case .lumen: return "AS3356"
        case .he: return "AS6939"
        case .cloudflare: return "AS13335"
        }
    }

    public var canonicalOrganization: String {
        switch self {
        case .cn2GIA: return "China Telecom CN2"
        case .cu9929: return "China Unicom CUII (AS9929)"
        case .cmin2: return "China Mobile International CMIN2"
        case .ct163: return "China Telecom 163"
        case .cu4837: return "China Unicom 169 (AS4837)"
        case .cmi: return "China Mobile International"
        case .ntt: return "NTT Communications"
        case .arelion: return "Arelion (Telia Carrier)"
        case .cogent: return "Cogent Communications"
        case .lumen: return "Lumen Technologies"
        case .he: return "Hurricane Electric"
        case .cloudflare: return "Cloudflare"
        }
    }

    public var isPremiumLine: Bool {
        switch self {
        case .cn2GIA, .cu9929, .cmin2:
            return true
        case .ct163, .cu4837, .cmi, .ntt, .arelion, .cogent, .lumen, .he, .cloudflare:
            return false
        }
    }
}

/// Offline classification result for a traceroute hop or egress IP.
public struct OfflineCarrierMatch: Sendable, Equatable, Hashable {
    public let carrier: CarrierLineKind
    public let asn: String
    public let organization: String
    public let carrierTag: String
    public let isPremiumLine: Bool
    public let location: String?
    public let countryCode: String?
    public let latitude: Double?
    public let longitude: Double?

    public init(
        carrier: CarrierLineKind,
        asn: String? = nil,
        organization: String? = nil,
        carrierTag: String? = nil,
        location: String? = nil,
        countryCode: String? = nil,
        latitude: Double? = nil,
        longitude: Double? = nil
    ) {
        self.carrier = carrier
        self.asn = asn ?? carrier.canonicalASN
        self.organization = organization ?? carrier.canonicalOrganization
        self.carrierTag = carrierTag ?? carrier.rawValue
        self.isPremiumLine = carrier.isPremiumLine
        self.location = location
        self.countryCode = countryCode
        self.latitude = latitude
        self.longitude = longitude
    }
}

/// Zero-network CIDR bitmask classifier, fail-closed IP literal validator,
/// and geodesic Haversine + optical-fiber speed-of-light physics guardrail.
public enum OfflineCarrierClassifier {
    /// Physical fiber round-trip speed guardrail:
    /// Light in silica fiber (~204 km/ms one-way) yields ~102 km one-way geodesic distance per 1 ms RTT.
    public static let fiberSpeedKmPerMsRTT: Double = 100.0

    /// Earth mean radius in kilometers.
    public static let earthRadiusKm: Double = 6_371.0

    /// Distances within a single metropolitan area (<= 150 km) are exempt from strict RTT physics checks.
    public static let metroAreaToleranceKm: Double = 150.0

    /// Minimum direct distance (km) before computing a meaningful detour ratio.
    public static let minimumDetourReferenceKm: Double = 200.0

    /// Path/direct distance ratio threshold to classify a confirmed geographic detour.
    public static let confirmedDetourRatioThreshold: Double = 1.55

    /// Minimum excess path distance (km) required alongside `confirmedDetourRatioThreshold`.
    public static let minimumDetourExcessKm: Double = 1_200.0

    // MARK: - Strict IPv4 / IPv6 Literal Parsing & Host Validation

    /// Strictly parses and canonicalizes a bare IPv4 or IPv6 literal (`inet_pton` + `inet_ntop`).
    /// Rejects whitespace, control characters, flag prefixes (`-`), scope IDs (`%`), brackets, and CIDR suffixes (`/`).
    public static func canonicalizeIPLiteral(_ raw: String) -> CanonicalIPLiteral? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.hasPrefix("-"),
              trimmed.unicodeScalars.allSatisfy({ scalar in
                  let v = scalar.value
                  return v >= 0x21 && v <= 0x7E
                      && scalar != "%" && scalar != "/" && scalar != "[" && scalar != "]"
              })
        else {
            return nil
        }

        var v4Addr = in_addr()
        if trimmed.withCString({ inet_pton(AF_INET, $0, &v4Addr) }) == 1 {
            var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &v4Addr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil else {
                return nil
            }
            let canonical = stringFromCCharBuffer(buf)
            return .v4(canonical: canonical, hostOrderValue: UInt32(bigEndian: v4Addr.s_addr))
        }

        var v6Addr = in6_addr()
        if trimmed.withCString({ inet_pton(AF_INET6, $0, &v6Addr) }) == 1 {
            var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            guard inet_ntop(AF_INET6, &v6Addr, &buf, socklen_t(INET6_ADDRSTRLEN)) != nil else {
                return nil
            }
            let canonical = stringFromCCharBuffer(buf)
            let bytes = withUnsafeBytes(of: &v6Addr) { Array($0) }
            return .v6(canonical: canonical, bytes: bytes)
        }

        return nil
    }

    /// Validates a user-supplied traceroute target host or IP literal against CLI flag injection and invalid syntax.
    /// Returns a normalized host or canonical IP string, or `nil` if rejected.
    public static func validateTracerouteTargetHost(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.hasPrefix("-"),
              trimmed.count <= 253
        else {
            return nil
        }

        if let ip = canonicalizeIPLiteral(trimmed) {
            return ip.canonicalString
        }

        // Strict ASCII hostname validation (blocks whitespace, control chars, shell metas, slashes, ports, colons)
        let lower = trimmed.lowercased()
        guard lower != "localhost",
              !lower.hasSuffix(".local"),
              !lower.hasPrefix("."),
              !lower.hasSuffix("..")
        else {
            return nil
        }

        let clean = lower.hasSuffix(".") ? String(lower.dropLast()) : lower
        let labels = clean.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2 else { return nil }

        for label in labels {
            guard !label.isEmpty,
                  label.count <= 63,
                  !label.hasPrefix("-"),
                  !label.hasSuffix("-"),
                  label.unicodeScalars.allSatisfy({ scalar in
                      (scalar >= "a" && scalar <= "z")
                          || (scalar >= "0" && scalar <= "9")
                          || scalar == "-"
                  })
            else {
                return nil
            }
        }
        return clean
    }

    // MARK: - Bitmask Address Scope & Fail-Closed Target Gate

    /// Classifies an IP literal string into its routing scope using exact bitmask checks.
    public static func classifyIPScope(_ raw: String) -> IPAddressScope {
        guard let literal = canonicalizeIPLiteral(raw) else {
            return .invalid
        }
        switch literal {
        case .v4(_, let value):
            return classifyIPv4Scope(value)
        case .v6(_, let bytes):
            return classifyIPv6Scope(bytes)
        }
    }

    /// Classifies an IPv4 address in host byte order using exact CIDR bitmasks.
    public static func classifyIPv4Scope(_ ip: UInt32) -> IPAddressScope {
        // 0.0.0.0/8 (Unspecified / This network)
        if matchesIPv4(ip, network: 0x0000_0000, prefix: 8) { return .unspecified }
        // 127.0.0.0/8 (Loopback)
        if matchesIPv4(ip, network: 0x7F00_0000, prefix: 8) { return .loopback }
        // 10.0.0.0/8 (RFC 1918)
        if matchesIPv4(ip, network: 0x0A00_0000, prefix: 8) { return .rfc1918 }
        // 172.16.0.0/12 (RFC 1918)
        if matchesIPv4(ip, network: 0xAC10_0000, prefix: 12) { return .rfc1918 }
        // 192.168.0.0/16 (RFC 1918)
        if matchesIPv4(ip, network: 0xC0A8_0000, prefix: 16) { return .rfc1918 }
        // 169.254.0.0/16 (Link-Local)
        if matchesIPv4(ip, network: 0xA9FE_0000, prefix: 16) { return .linkLocal }
        // 100.64.0.0/10 (RFC 6598 CGNAT)
        if matchesIPv4(ip, network: 0x6440_0000, prefix: 10) { return .cgnat }
        // 198.18.0.0/15 (RFC 2544 / TUN Fake-IP pool)
        if matchesIPv4(ip, network: 0xC612_0000, prefix: 15) { return .fakeIP }
        // 192.0.0.0/24 (IETF Protocol Assignments), 224.0.0.0/4 (Multicast), 240.0.0.0/4 (Reserved)
        if matchesIPv4(ip, network: 0xC000_0000, prefix: 24) { return .multicastOrReserved }
        if matchesIPv4(ip, network: 0xE000_0000, prefix: 4) { return .multicastOrReserved }
        if matchesIPv4(ip, network: 0xF000_0000, prefix: 4) { return .multicastOrReserved }
        return .publicRoutable
    }

    /// Classifies an IPv6 16-byte address using exact bitmask checks (including `::ffff:0:0/96` unwrapping).
    public static func classifyIPv6Scope(_ bytes: [UInt8]) -> IPAddressScope {
        guard bytes.count == 16 else { return .invalid }

        // Unwrap IPv4-mapped IPv6 (`::ffff:0:0/96`)
        if let mappedV4 = NoProxyMatcher.unwrapIPv4MappedIPv6(bytes) {
            return classifyIPv4Scope(mappedV4)
        }

        // ::/128 Unspecified
        if bytes.allSatisfy({ $0 == 0 }) {
            return .unspecified
        }
        // ::1/128 Loopback
        if bytes[0..<15].allSatisfy({ $0 == 0 }) && bytes[15] == 1 {
            return .loopback
        }
        // fe80::/10 Link-Local
        if bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80 {
            return .linkLocal
        }
        // fc00::/7 Unique Local IPv6 (ULA)
        if (bytes[0] & 0xFE) == 0xFC {
            return .uniqueLocalIPv6
        }
        // ff00::/8 Multicast
        if bytes[0] == 0xFF {
            return .multicastOrReserved
        }
        // 2000::/3 Global Unicast (note: caller tests may use 2001:db8::/32 documentation literals)
        if (bytes[0] & 0xE0) == 0x20 {
            return .publicRoutable
        }
        return .multicastOrReserved
    }

    /// Returns `true` if `rawIP` falls inside the TUN Fake-IP pool (`198.18.0.0/15` or mapped IPv6).
    public static func isFakeIP(_ rawIP: String) -> Bool {
        classifyIPScope(rawIP) == .fakeIP
    }

    /// Returns `true` if `rawIP` is any non-public address (RFC1918, Loopback, Link-Local, CGNAT, Fake-IP, ULA, Multicast).
    public static func isPrivateOrReserved(_ rawIP: String) -> Bool {
        classifyIPScope(rawIP).isPrivateOrFakeIP
    }

    /// Fail-closed gate: returns `true` only when `rawIP` is a strictly valid, canonicalized, public routable IP.
    public static func isPublicRoutableTarget(_ rawIP: String) -> Bool {
        if case .allowed = evaluateTraceTargetGate(rawIP) {
            return true
        }
        return false
    }

    /// Fail-closed gate returning canonicalized IP + address family or the exact blocking scope reason.
    public static func evaluateTraceTargetGate(_ rawIP: String) -> TraceTargetGateResult {
        guard let literal = canonicalizeIPLiteral(rawIP) else {
            return .blocked(scope: .invalid)
        }
        let scope: IPAddressScope
        switch literal {
        case .v4(_, let value):
            scope = classifyIPv4Scope(value)
        case .v6(_, let bytes):
            scope = classifyIPv6Scope(bytes)
        }
        guard scope == .publicRoutable else {
            return .blocked(scope: scope)
        }
        return .allowed(canonicalIP: literal.canonicalString, isIPv6: literal.isIPv6)
    }

    // MARK: - Zero-Network CIDR & ASN Carrier Classifier

    private struct IPv4CIDRRule: Sendable {
        let network: UInt32
        let prefix: Int
        let carrier: CarrierLineKind
    }

    private struct IPv6CIDRRule: Sendable {
        let prefixBytes: [UInt8]
        let prefixLength: Int
        let carrier: CarrierLineKind
    }

    private static let ipv4CIDRRules: [IPv4CIDRRule] = [
        // CN2 GIA (AS4809)
        IPv4CIDRRule(network: ipv4(59, 43, 0, 0), prefix: 16, carrier: .cn2GIA),

        // China Unicom CUII 9929 (AS9929)
        IPv4CIDRRule(network: ipv4(218, 105, 0, 0), prefix: 16, carrier: .cu9929),
        IPv4CIDRRule(network: ipv4(210, 51, 0, 0), prefix: 16, carrier: .cu9929),
        IPv4CIDRRule(network: ipv4(210, 14, 128, 0), prefix: 17, carrier: .cu9929),

        // China Mobile CMIN2 (AS58807) - longer prefixes take precedence over CMI
        IPv4CIDRRule(network: ipv4(223, 118, 32, 0), prefix: 24, carrier: .cmin2),
        IPv4CIDRRule(network: ipv4(223, 119, 8, 0), prefix: 21, carrier: .cmin2),
        IPv4CIDRRule(network: ipv4(223, 120, 128, 0), prefix: 17, carrier: .cmin2),

        // China Telecom 163 (AS4134)
        IPv4CIDRRule(network: ipv4(202, 97, 0, 0), prefix: 16, carrier: .ct163),

        // China Unicom 4837 (AS4837)
        IPv4CIDRRule(network: ipv4(219, 158, 0, 0), prefix: 16, carrier: .cu4837),

        // China Mobile International CMI (AS58453)
        IPv4CIDRRule(network: ipv4(223, 120, 0, 0), prefix: 17, carrier: .cmi),
        IPv4CIDRRule(network: ipv4(223, 118, 0, 0), prefix: 17, carrier: .cmi),
        IPv4CIDRRule(network: ipv4(221, 183, 0, 0), prefix: 16, carrier: .cmi),

        // NTT (AS2914)
        IPv4CIDRRule(network: ipv4(129, 250, 0, 0), prefix: 16, carrier: .ntt),

        // Arelion / Telia (AS1299)
        IPv4CIDRRule(network: ipv4(62, 115, 0, 0), prefix: 16, carrier: .arelion),
        IPv4CIDRRule(network: ipv4(80, 91, 248, 0), prefix: 21, carrier: .arelion),

        // Cogent (AS174)
        IPv4CIDRRule(network: ipv4(154, 54, 0, 0), prefix: 16, carrier: .cogent),
        IPv4CIDRRule(network: ipv4(130, 117, 0, 0), prefix: 16, carrier: .cogent),
        IPv4CIDRRule(network: ipv4(66, 28, 0, 0), prefix: 16, carrier: .cogent),

        // Lumen / Level 3 (AS3356)
        IPv4CIDRRule(network: ipv4(4, 68, 0, 0), prefix: 14, carrier: .lumen),

        // Hurricane Electric (AS6939)
        IPv4CIDRRule(network: ipv4(184, 105, 0, 0), prefix: 16, carrier: .he),
        IPv4CIDRRule(network: ipv4(72, 52, 92, 0), prefix: 22, carrier: .he),
        IPv4CIDRRule(network: ipv4(216, 218, 128, 0), prefix: 17, carrier: .he),

        // Cloudflare (AS13335)
        IPv4CIDRRule(network: ipv4(103, 21, 244, 0), prefix: 22, carrier: .cloudflare),
        IPv4CIDRRule(network: ipv4(103, 22, 200, 0), prefix: 22, carrier: .cloudflare),
        IPv4CIDRRule(network: ipv4(103, 31, 4, 0), prefix: 22, carrier: .cloudflare),
        IPv4CIDRRule(network: ipv4(104, 16, 0, 0), prefix: 12, carrier: .cloudflare),
        IPv4CIDRRule(network: ipv4(108, 162, 192, 0), prefix: 18, carrier: .cloudflare),
        IPv4CIDRRule(network: ipv4(141, 101, 64, 0), prefix: 18, carrier: .cloudflare),
        IPv4CIDRRule(network: ipv4(162, 158, 0, 0), prefix: 15, carrier: .cloudflare),
        IPv4CIDRRule(network: ipv4(172, 64, 0, 0), prefix: 13, carrier: .cloudflare),
        IPv4CIDRRule(network: ipv4(173, 245, 48, 0), prefix: 20, carrier: .cloudflare),
        IPv4CIDRRule(network: ipv4(188, 114, 96, 0), prefix: 20, carrier: .cloudflare),
        IPv4CIDRRule(network: ipv4(190, 93, 240, 0), prefix: 20, carrier: .cloudflare),
        IPv4CIDRRule(network: ipv4(197, 234, 240, 0), prefix: 22, carrier: .cloudflare),
        IPv4CIDRRule(network: ipv4(198, 41, 128, 0), prefix: 17, carrier: .cloudflare)
    ]

    private static let ipv6CIDRRules: [IPv6CIDRRule] = [
        // Hurricane Electric 2001:470::/32
        IPv6CIDRRule(prefixBytes: [0x20, 0x01, 0x04, 0x70], prefixLength: 32, carrier: .he),
        // Cloudflare IPv6 blocks
        IPv6CIDRRule(prefixBytes: [0x26, 0x06, 0x47, 0x00], prefixLength: 32, carrier: .cloudflare),
        IPv6CIDRRule(prefixBytes: [0x28, 0x03, 0xF8, 0x00], prefixLength: 32, carrier: .cloudflare),
        IPv6CIDRRule(prefixBytes: [0x24, 0x00, 0xCB, 0x00], prefixLength: 32, carrier: .cloudflare),
        IPv6CIDRRule(prefixBytes: [0x24, 0x05, 0xB5, 0x00], prefixLength: 32, carrier: .cloudflare),
        IPv6CIDRRule(prefixBytes: [0x24, 0x05, 0x81, 0x00], prefixLength: 32, carrier: .cloudflare),
        IPv6CIDRRule(prefixBytes: [0x2A, 0x06, 0x98, 0xC0], prefixLength: 29, carrier: .cloudflare),
        IPv6CIDRRule(prefixBytes: [0x2C, 0x0F, 0xF2, 0x48], prefixLength: 32, carrier: .cloudflare)
    ]

    private static let asnMapping: [String: CarrierLineKind] = [
        "AS4809": .cn2GIA,
        "AS9929": .cu9929,
        "AS58807": .cmin2,
        "AS4134": .ct163,
        "AS4837": .cu4837,
        "AS58453": .cmi,
        "AS2914": .ntt,
        "AS1299": .arelion,
        "AS174": .cogent,
        "AS3356": .lumen,
        "AS6939": .he,
        "AS13335": .cloudflare
    ]

    /// Classifies an IP / ASN / Organization in 0ms with zero network I/O.
    /// Precedence: explicit ASN -> longest-prefix CIDR bitmask -> organization keyword fallback.
    public static func classify(
        ip: String? = nil,
        asn: String? = nil,
        org: String? = nil
    ) -> OfflineCarrierMatch? {
        if let asn, let normalizedASN = extractCanonicalASN(from: asn),
           let carrier = asnMapping[normalizedASN]
        {
            return OfflineCarrierMatch(
                carrier: carrier,
                asn: normalizedASN,
                organization: (org?.isEmpty == false) ? org : carrier.canonicalOrganization,
                countryCode: defaultCountryCode(for: carrier)
            )
        }

        if let ip, let literal = canonicalizeIPLiteral(ip) {
            if let cidrCarrier = matchCIDR(literal) {
                return OfflineCarrierMatch(
                    carrier: cidrCarrier,
                    asn: (asn?.isEmpty == false) ? asn : cidrCarrier.canonicalASN,
                    organization: (org?.isEmpty == false) ? org : cidrCarrier.canonicalOrganization,
                    countryCode: defaultCountryCode(for: cidrCarrier)
                )
            }
        }

        if let org, let orgCarrier = matchOrganizationHint(org) {
            return OfflineCarrierMatch(
                carrier: orgCarrier,
                asn: (asn?.isEmpty == false) ? asn : orgCarrier.canonicalASN,
                organization: org,
                countryCode: defaultCountryCode(for: orgCarrier)
            )
        }

        return nil
    }

    private static func defaultCountryCode(for carrier: CarrierLineKind) -> String? {
        switch carrier {
        case .cn2GIA, .cu9929, .ct163, .cu4837:
            return "CN"
        case .cmin2, .cmi, .ntt, .arelion, .cogent, .lumen, .he, .cloudflare:
            return nil
        }
    }

    // MARK: - Zero-Network Global POP / City Coordinate Lookup

    private struct POPGeoEntry: Sendable {
        let location: String
        let countryCode: String
        let latitude: Double
        let longitude: Double
    }

    private nonisolated static let iataPOPTable: [String: POPGeoEntry] = [
        "SJC": POPGeoEntry(location: "San Jose, US", countryCode: "US", latitude: 37.3382, longitude: -121.8863),
        "SFO": POPGeoEntry(location: "San Francisco, US", countryCode: "US", latitude: 37.7749, longitude: -122.4194),
        "LAX": POPGeoEntry(location: "Los Angeles, US", countryCode: "US", latitude: 34.0522, longitude: -118.2437),
        "SEA": POPGeoEntry(location: "Seattle, US", countryCode: "US", latitude: 47.6062, longitude: -122.3321),
        "PDX": POPGeoEntry(location: "Portland, US", countryCode: "US", latitude: 45.5152, longitude: -122.6784),
        "DEN": POPGeoEntry(location: "Denver, US", countryCode: "US", latitude: 39.7392, longitude: -104.9903),
        "DFW": POPGeoEntry(location: "Dallas, US", countryCode: "US", latitude: 32.7767, longitude: -96.7970),
        "IAH": POPGeoEntry(location: "Houston, US", countryCode: "US", latitude: 29.7604, longitude: -95.3698),
        "ORD": POPGeoEntry(location: "Chicago, US", countryCode: "US", latitude: 41.8781, longitude: -87.6298),
        "ATL": POPGeoEntry(location: "Atlanta, US", countryCode: "US", latitude: 33.7490, longitude: -84.3880),
        "MIA": POPGeoEntry(location: "Miami, US", countryCode: "US", latitude: 25.7617, longitude: -80.1918),
        "IAD": POPGeoEntry(location: "Ashburn, US", countryCode: "US", latitude: 39.0438, longitude: -77.4874),
        "EWR": POPGeoEntry(location: "Newark, US", countryCode: "US", latitude: 40.7357, longitude: -74.1724),
        "JFK": POPGeoEntry(location: "New York, US", countryCode: "US", latitude: 40.7128, longitude: -74.0060),
        "BOS": POPGeoEntry(location: "Boston, US", countryCode: "US", latitude: 42.3601, longitude: -71.0589),
        "YVR": POPGeoEntry(location: "Vancouver, CA", countryCode: "CA", latitude: 49.2827, longitude: -123.1207),
        "YYZ": POPGeoEntry(location: "Toronto, CA", countryCode: "CA", latitude: 43.6532, longitude: -79.3832),
        "NRT": POPGeoEntry(location: "Tokyo, JP", countryCode: "JP", latitude: 35.6762, longitude: 139.6503),
        "HND": POPGeoEntry(location: "Tokyo, JP", countryCode: "JP", latitude: 35.6762, longitude: 139.6503),
        "TYO": POPGeoEntry(location: "Tokyo, JP", countryCode: "JP", latitude: 35.6762, longitude: 139.6503),
        "KIX": POPGeoEntry(location: "Osaka, JP", countryCode: "JP", latitude: 34.6937, longitude: 135.5023),
        "OSA": POPGeoEntry(location: "Osaka, JP", countryCode: "JP", latitude: 34.6937, longitude: 135.5023),
        "ICN": POPGeoEntry(location: "Seoul, KR", countryCode: "KR", latitude: 37.5665, longitude: 126.9780),
        "SEL": POPGeoEntry(location: "Seoul, KR", countryCode: "KR", latitude: 37.5665, longitude: 126.9780),
        "TPE": POPGeoEntry(location: "Taipei, TW", countryCode: "TW", latitude: 25.0330, longitude: 121.5654),
        "KHH": POPGeoEntry(location: "Kaohsiung, TW", countryCode: "TW", latitude: 22.6273, longitude: 120.3014),
        "HKG": POPGeoEntry(location: "Hong Kong, HK", countryCode: "HK", latitude: 22.3193, longitude: 114.1694),
        "MFM": POPGeoEntry(location: "Macau, MO", countryCode: "MO", latitude: 22.1987, longitude: 113.5439),
        "SHA": POPGeoEntry(location: "Shanghai, CN", countryCode: "CN", latitude: 31.2304, longitude: 121.4737),
        "PVG": POPGeoEntry(location: "Shanghai, CN", countryCode: "CN", latitude: 31.2304, longitude: 121.4737),
        "PEK": POPGeoEntry(location: "Beijing, CN", countryCode: "CN", latitude: 39.9042, longitude: 116.4074),
        "BJS": POPGeoEntry(location: "Beijing, CN", countryCode: "CN", latitude: 39.9042, longitude: 116.4074),
        "CAN": POPGeoEntry(location: "Guangzhou, CN", countryCode: "CN", latitude: 23.1291, longitude: 113.2644),
        "SZX": POPGeoEntry(location: "Shenzhen, CN", countryCode: "CN", latitude: 22.5431, longitude: 114.0579),
        "CTU": POPGeoEntry(location: "Chengdu, CN", countryCode: "CN", latitude: 30.5728, longitude: 104.0668),
        "SIN": POPGeoEntry(location: "Singapore, SG", countryCode: "SG", latitude: 1.3521, longitude: 103.8198),
        "MNL": POPGeoEntry(location: "Manila, PH", countryCode: "PH", latitude: 14.5995, longitude: 120.9842),
        "BKK": POPGeoEntry(location: "Bangkok, TH", countryCode: "TH", latitude: 13.7563, longitude: 100.5018),
        "KUL": POPGeoEntry(location: "Kuala Lumpur, MY", countryCode: "MY", latitude: 3.1390, longitude: 101.6869),
        "CGK": POPGeoEntry(location: "Jakarta, ID", countryCode: "ID", latitude: -6.2088, longitude: 106.8456),
        "SGN": POPGeoEntry(location: "Ho Chi Minh City, VN", countryCode: "VN", latitude: 10.8231, longitude: 106.6297),
        "HAN": POPGeoEntry(location: "Hanoi, VN", countryCode: "VN", latitude: 21.0278, longitude: 105.8342),
        "BOM": POPGeoEntry(location: "Mumbai, IN", countryCode: "IN", latitude: 19.0760, longitude: 72.8777),
        "DEL": POPGeoEntry(location: "New Delhi, IN", countryCode: "IN", latitude: 28.6139, longitude: 77.2090),
        "DXB": POPGeoEntry(location: "Dubai, AE", countryCode: "AE", latitude: 25.2048, longitude: 55.2708),
        "FRA": POPGeoEntry(location: "Frankfurt, DE", countryCode: "DE", latitude: 50.1109, longitude: 8.6821),
        "LHR": POPGeoEntry(location: "London, GB", countryCode: "GB", latitude: 51.5074, longitude: -0.1278),
        "LON": POPGeoEntry(location: "London, GB", countryCode: "GB", latitude: 51.5074, longitude: -0.1278),
        "AMS": POPGeoEntry(location: "Amsterdam, NL", countryCode: "NL", latitude: 52.3676, longitude: 4.9041),
        "CDG": POPGeoEntry(location: "Paris, FR", countryCode: "FR", latitude: 48.8566, longitude: 2.3522),
        "PAR": POPGeoEntry(location: "Paris, FR", countryCode: "FR", latitude: 48.8566, longitude: 2.3522),
        "ZRH": POPGeoEntry(location: "Zurich, CH", countryCode: "CH", latitude: 47.3769, longitude: 8.5417),
        "MAD": POPGeoEntry(location: "Madrid, ES", countryCode: "ES", latitude: 40.4168, longitude: -3.7038),
        "MXP": POPGeoEntry(location: "Milan, IT", countryCode: "IT", latitude: 45.4642, longitude: 9.1900),
        "ARN": POPGeoEntry(location: "Stockholm, SE", countryCode: "SE", latitude: 59.3293, longitude: 18.0686),
        "WAW": POPGeoEntry(location: "Warsaw, PL", countryCode: "PL", latitude: 52.2297, longitude: 21.0122),
        "SYD": POPGeoEntry(location: "Sydney, AU", countryCode: "AU", latitude: -33.8688, longitude: 151.2093),
        "MEL": POPGeoEntry(location: "Melbourne, AU", countryCode: "AU", latitude: -37.8136, longitude: 144.9631),
        "AKL": POPGeoEntry(location: "Auckland, NZ", countryCode: "NZ", latitude: -36.8485, longitude: 174.7633),
        "GRU": POPGeoEntry(location: "Sao Paulo, BR", countryCode: "BR", latitude: -23.5505, longitude: -46.6333)
    ]

    private nonisolated static let cityPOPTable: [String: String] = [
        "san jose": "SJC",
        "san francisco": "SFO",
        "los angeles": "LAX",
        "seattle": "SEA",
        "portland": "PDX",
        "denver": "DEN",
        "dallas": "DFW",
        "houston": "IAH",
        "chicago": "ORD",
        "atlanta": "ATL",
        "miami": "MIA",
        "ashburn": "IAD",
        "washington": "IAD",
        "newark": "EWR",
        "new york": "JFK",
        "new york city": "JFK",
        "boston": "BOS",
        "vancouver": "YVR",
        "toronto": "YYZ",
        "tokyo": "NRT",
        "osaka": "KIX",
        "seoul": "ICN",
        "incheon": "ICN",
        "taipei": "TPE",
        "kaohsiung": "KHH",
        "hong kong": "HKG",
        "macau": "MFM",
        "shanghai": "SHA",
        "beijing": "PEK",
        "guangzhou": "CAN",
        "shenzhen": "SZX",
        "chengdu": "CTU",
        "singapore": "SIN",
        "manila": "MNL",
        "bangkok": "BKK",
        "kuala lumpur": "KUL",
        "jakarta": "CGK",
        "ho chi minh": "SGN",
        "ho chi minh city": "SGN",
        "hanoi": "HAN",
        "mumbai": "BOM",
        "new delhi": "DEL",
        "delhi": "DEL",
        "dubai": "DXB",
        "frankfurt": "FRA",
        "frankfurt am main": "FRA",
        "london": "LHR",
        "amsterdam": "AMS",
        "paris": "CDG",
        "zurich": "ZRH",
        "madrid": "MAD",
        "milan": "MXP",
        "stockholm": "ARN",
        "warsaw": "WAW",
        "sydney": "SYD",
        "melbourne": "MEL",
        "auckland": "AKL",
        "sao paulo": "GRU",
        "上海": "SHA",
        "北京": "PEK",
        "广州": "CAN",
        "深圳": "SZX",
        "成都": "CTU",
        "香港": "HKG",
        "澳门": "MFM",
        "台北": "TPE",
        "东京": "NRT",
        "大阪": "KIX",
        "首尔": "ICN",
        "新加坡": "SIN",
        "马尼拉": "MNL",
        "曼谷": "BKK",
        "吉隆坡": "KUL",
        "雅加达": "CGK",
        "孟买": "BOM",
        "迪拜": "DXB",
        "洛杉矶": "LAX",
        "圣何塞": "SJC",
        "旧金山": "SFO",
        "西雅图": "SEA",
        "纽约": "JFK",
        "纽瓦克": "EWR",
        "阿什本": "IAD",
        "芝加哥": "ORD",
        "达拉斯": "DFW",
        "丹佛": "DEN",
        "迈阿密": "MIA",
        "亚特兰大": "ATL",
        "温哥华": "YVR",
        "多伦多": "YYZ",
        "法兰克福": "FRA",
        "伦敦": "LHR",
        "阿姆斯特丹": "AMS",
        "巴黎": "CDG",
        "苏黎世": "ZRH",
        "悉尼": "SYD",
        "墨尔本": "MEL",
        "奥克兰": "AKL"
    ]

    /// Resolves a Cloudflare/CDN 3-letter IATA colo code or city name to approximate coordinates in 0ms
    /// with zero network I/O for 3D globe rendering.
    public nonisolated static func lookupPOPCoordinate(
        coloOrCity: String
    ) -> (location: String, countryCode: String, latitude: Double, longitude: Double)? {
        let trimmed = coloOrCity.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let upper = trimmed.uppercased()
        if let entry = iataPOPTable[upper] {
            return (entry.location, entry.countryCode, entry.latitude, entry.longitude)
        }

        let lower = trimmed.lowercased()
        if let code = cityPOPTable[lower], let entry = iataPOPTable[code] {
            return (entry.location, entry.countryCode, entry.latitude, entry.longitude)
        }

        // Check primary segment before common delimiters (",", "(", "/", "·") such as "Tokyo, JP" or "Los Angeles (US)".
        if let delimiterIdx = lower.firstIndex(where: { $0 == "," || $0 == "(" || $0 == "/" || $0 == "·" }) {
            let primary = lower[..<delimiterIdx].trimmingCharacters(in: .whitespacesAndNewlines)
            if let entry = iataPOPTable[primary.uppercased()] {
                return (entry.location, entry.countryCode, entry.latitude, entry.longitude)
            }
            if let code = cityPOPTable[primary], let entry = iataPOPTable[code] {
                return (entry.location, entry.countryCode, entry.latitude, entry.longitude)
            }
        }

        // Tokenize on punctuation/whitespace to match standalone 3-letter POP codes (e.g. "US · LAX").
        let tokens = trimmed.components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
        for token in tokens where token.count == 3 {
            if let entry = iataPOPTable[token.uppercased()] {
                return (entry.location, entry.countryCode, entry.latitude, entry.longitude)
            }
        }

        // Match multi-word city phrases cleanly at word boundaries.
        let paddedLower = " " + tokens.map { $0.lowercased() }.joined(separator: " ") + " "
        for (city, code) in cityPOPTable where paddedLower.contains(" \(city) ") {
            if let entry = iataPOPTable[code] {
                return (entry.location, entry.countryCode, entry.latitude, entry.longitude)
            }
        }

        return nil
    }

    private static func matchCIDR(_ literal: CanonicalIPLiteral) -> CarrierLineKind? {
        switch literal {
        case .v4(_, let value):
            return matchIPv4CIDR(value)
        case .v6(_, let bytes):
            if let mappedV4 = NoProxyMatcher.unwrapIPv4MappedIPv6(bytes) {
                return matchIPv4CIDR(mappedV4)
            }
            var bestPrefix = -1
            var bestCarrier: CarrierLineKind?
            for rule in ipv6CIDRRules where matchesIPv6Prefix(bytes, prefixBytes: rule.prefixBytes, prefixLength: rule.prefixLength) {
                if rule.prefixLength > bestPrefix {
                    bestPrefix = rule.prefixLength
                    bestCarrier = rule.carrier
                }
            }
            return bestCarrier
        }
    }

    private static func matchIPv4CIDR(_ value: UInt32) -> CarrierLineKind? {
        var bestPrefix = -1
        var bestCarrier: CarrierLineKind?
        for rule in ipv4CIDRRules where matchesIPv4(value, network: rule.network, prefix: rule.prefix) {
            if rule.prefix > bestPrefix {
                bestPrefix = rule.prefix
                bestCarrier = rule.carrier
            }
        }
        return bestCarrier
    }

    private static func extractCanonicalASN(from raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("AS") {
            let remainder = trimmed.dropFirst(2)
            let digits = remainder.prefix(while: \.isNumber)
            guard !digits.isEmpty else { return nil }
            return "AS\(digits)"
        }
        if trimmed.allSatisfy(\.isNumber) {
            return "AS\(trimmed)"
        }
        return nil
    }

    private static func matchOrganizationHint(_ org: String) -> CarrierLineKind? {
        let lower = org.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return nil }
        if lower.contains("cn2") || lower.contains("next generation carrying") { return .cn2GIA }
        if lower.contains("cmin2") { return .cmin2 }
        if lower.contains("9929") || lower.contains("cuii") { return .cu9929 }
        if lower.contains("4837") { return .cu4837 }
        if lower.contains("chinanet") || lower.contains("163") { return .ct163 }
        if lower.contains("china mobile international") || lower.contains("cmi") { return .cmi }
        if lower.contains("ntt") { return .ntt }
        if lower.contains("arelion") || lower.contains("telia") || lower.contains("twelve99") { return .arelion }
        if lower.contains("cogent") { return .cogent }
        if lower.contains("lumen") || lower.contains("level 3") || lower.contains("level3") || lower.contains("centurylink") { return .lumen }
        if lower.contains("hurricane electric") { return .he }
        if lower.contains("cloudflare") { return .cloudflare }
        return nil
    }

    // MARK: - Haversine Spherical Distance & Speed-of-Light Detour Guardrail

    /// Computes spherical geodesic distance in kilometers between two WGS-84 coordinates.
    public static func haversineDistanceKm(
        lat1: Double,
        lon1: Double,
        lat2: Double,
        lon2: Double
    ) -> Double {
        guard isValidCoordinate(lat: lat1, lon: lon1),
              isValidCoordinate(lat: lat2, lon: lon2)
        else {
            return 0
        }
        let dLat = (lat2 - lat1) * .pi / 180.0
        let dLon = (lon2 - lon1) * .pi / 180.0
        let rLat1 = lat1 * .pi / 180.0
        let rLat2 = lat2 * .pi / 180.0

        let sinHalfLat = sin(dLat * 0.5)
        let sinHalfLon = sin(dLon * 0.5)
        let a = sinHalfLat * sinHalfLat + cos(rLat1) * cos(rLat2) * sinHalfLon * sinHalfLon
        let clampedA = min(1.0, max(0.0, a))
        let c = 2.0 * atan2(sqrt(clampedA), sqrt(1.0 - clampedA))
        return earthRadiusKm * c
    }

    /// Returns `true` when traveling `distanceKm` one-way within round-trip `rttMs` violates
    /// the optical-fiber speed-of-light limit (`100 km/ms`), preventing Anycast GeoIP mislocalization
    /// from producing false detour verdicts.
    public static func violatesSpeedOfLight(distanceKm: Double, rttMs: Double) -> Bool {
        guard distanceKm > metroAreaToleranceKm else { return false }
        guard rttMs.isFinite, rttMs > 0 else { return true }
        return distanceKm > (rttMs * fiberSpeedKmPerMsRTT)
    }

    /// Evaluates route hops (and optional explicit carrier line override) to produce a physics-guarded
    /// `RouteDetourVerdict` and marks detour hops when a confirmed geographic backtrack occurs.
    public static func evaluateDetourVerdict(
        hops: [TracerouteHop],
        earlyStoppedReason: RouteTraceEarlyStopReason? = nil,
        isRestrictedRegion: Bool = false
    ) -> (hops: [TracerouteHop], verdict: RouteDetourVerdict) {
        if earlyStoppedReason == .fakeIPHop {
            return (
                hops,
                RouteDetourVerdict(
                    status: .tunEncapsulated,
                    summary: "TUN / Fake-IP",
                    physicsGuarded: false
                )
            )
        }

        let dominantCarrier = inferDominantCarrier(from: hops)

        if isRestrictedRegion {
            return (
                hops,
                RouteDetourVerdict(
                    status: .egressRestricted,
                    summary: "Egress region restricted",
                    physicsGuarded: false,
                    carrierLine: dominantCarrier?.rawValue
                )
            )
        }

        struct GeoPoint {
            let arrayIndex: Int
            let lat: Double
            let lon: Double
            let rttMs: Double
            let deltaRttMs: Double?
            let countryCode: String?
        }

        var geoPoints: [GeoPoint] = []
        geoPoints.reserveCapacity(hops.count)
        for (idx, hop) in hops.enumerated() where !hop.isSilent && !hop.isPrivateOrFakeIP {
            if let lat = hop.latitude, let lon = hop.longitude,
               isValidCoordinate(lat: lat, lon: lon),
               let rtt = hop.rttMs
            {
                geoPoints.append(
                    GeoPoint(
                        arrayIndex: idx,
                        lat: lat,
                        lon: lon,
                        rttMs: rtt,
                        deltaRttMs: hop.deltaRttMs,
                        countryCode: hop.countryCode
                    )
                )
            }
        }

        guard geoPoints.count >= 2 else {
            let status: RouteDetourStatus = earlyStoppedReason == .consecutiveSilentHops
                ? .inconclusive
                : (dominantCarrier?.isPremiumLine == true ? .directOptimal : .directStandard)
            return (
                hops,
                RouteDetourVerdict(
                    status: status,
                    summary: status == .inconclusive ? "Insufficient geolocation hops" : (dominantCarrier?.rawValue ?? "Direct"),
                    physicsGuarded: false,
                    carrierLine: dominantCarrier?.rawValue
                )
            )
        }

        let origin = geoPoints[0]
        let destination = geoPoints[geoPoints.count - 1]
        let directKm = haversineDistanceKm(
            lat1: origin.lat,
            lon1: origin.lon,
            lat2: destination.lat,
            lon2: destination.lon
        )

        var pathKm = 0.0
        var physicsGuarded = false
        var suspectedDetourIndices = Set<Int>()

        for i in 1..<geoPoints.count {
            let prev = geoPoints[i - 1]
            let curr = geoPoints[i]
            let segKm = haversineDistanceKm(lat1: prev.lat, lon1: prev.lon, lat2: curr.lat, lon2: curr.lon)
            let prevFromOriginKm = haversineDistanceKm(lat1: origin.lat, lon1: origin.lon, lat2: prev.lat, lon2: prev.lon)
            let fromOriginKm = haversineDistanceKm(lat1: origin.lat, lon1: origin.lon, lat2: curr.lat, lon2: curr.lon)
            let halfLoopKm = 0.5 * (prevFromOriginKm + segKm + fromOriginKm)

            // Guard 1: Impossible total distance from origin within observed RTT.
            if violatesSpeedOfLight(distanceKm: fromOriginKm, rttMs: curr.rttMs) {
                physicsGuarded = true
            }
            // Guard 2: Round-trip loop triangle inequality across (origin -> prev -> curr -> origin),
            // immune to single-hop ICMP control-plane jitter and catching Anycast RTT inversions.
            if segKm > metroAreaToleranceKm && violatesSpeedOfLight(distanceKm: halfLoopKm, rttMs: curr.rttMs) {
                physicsGuarded = true
            }

            pathKm += segKm

            let distFromPrevToDest = haversineDistanceKm(lat1: prev.lat, lon1: prev.lon, lat2: destination.lat, lon2: destination.lon)
            let distFromCurrToDest = haversineDistanceKm(lat1: curr.lat, lon1: curr.lon, lat2: destination.lat, lon2: destination.lon)
            if distFromCurrToDest > distFromPrevToDest + 400.0 || segKm > max(directKm * 0.9, 1_500.0) {
                suspectedDetourIndices.insert(curr.arrayIndex)
            }
        }

        let ratio: Double? = directKm >= minimumDetourReferenceKm ? (pathKm / directKm) : nil

        if physicsGuarded {
            let cleanedHops = hops.map { hop in
                TracerouteHop(
                    hop: hop.hop,
                    ip: hop.ip,
                    rttMs: hop.rttMs,
                    deltaRttMs: hop.deltaRttMs,
                    lossPercent: hop.lossPercent,
                    asn: hop.asn,
                    org: hop.org,
                    location: hop.location,
                    countryCode: hop.countryCode,
                    latitude: hop.latitude,
                    longitude: hop.longitude,
                    carrierTag: hop.carrierTag,
                    rdns: hop.rdns,
                    isDetour: false,
                    isSilent: hop.isSilent,
                    isPrivateOrFakeIP: hop.isPrivateOrFakeIP,
                    isBottleneck: hop.isBottleneck
                )
            }
            return (
                cleanedHops,
                RouteDetourVerdict(
                    status: .inconclusive,
                    summary: "Anycast physics guard triggered",
                    detourRatio: ratio,
                    directKm: directKm,
                    pathKm: pathKm,
                    physicsGuarded: true,
                    carrierLine: dominantCarrier?.rawValue
                )
            )
        }

        let isConfirmedDetour: Bool = {
            guard let ratio else { return false }
            return ratio >= confirmedDetourRatioThreshold && (pathKm - directKm) >= minimumDetourExcessKm
        }()

        let viaCountries = geoPoints.compactMap(\.countryCode).reduce(into: [String]()) { acc, code in
            if acc.last != code { acc.append(code) }
        }

        if isConfirmedDetour {
            let updatedHops = hops.enumerated().map { idx, hop in
                let flagged = hop.isDetour || suspectedDetourIndices.contains(idx)
                return TracerouteHop(
                    hop: hop.hop,
                    ip: hop.ip,
                    rttMs: hop.rttMs,
                    deltaRttMs: hop.deltaRttMs,
                    lossPercent: hop.lossPercent,
                    asn: hop.asn,
                    org: hop.org,
                    location: hop.location,
                    countryCode: hop.countryCode,
                    latitude: hop.latitude,
                    longitude: hop.longitude,
                    carrierTag: hop.carrierTag,
                    rdns: hop.rdns,
                    isDetour: flagged,
                    isSilent: hop.isSilent,
                    isPrivateOrFakeIP: hop.isPrivateOrFakeIP,
                    isBottleneck: hop.isBottleneck
                )
            }
            return (
                updatedHops,
                RouteDetourVerdict(
                    status: .detourDetected,
                    summary: viaCountries.joined(separator: " -> "),
                    detourRatio: ratio,
                    directKm: directKm,
                    pathKm: pathKm,
                    physicsGuarded: false,
                    carrierLine: dominantCarrier?.rawValue,
                    viaCountries: viaCountries
                )
            )
        }

        let healthyStatus: RouteDetourStatus = (dominantCarrier?.isPremiumLine == true || (ratio ?? 1.0) <= 1.25)
            ? .directOptimal
            : .directStandard

        return (
            hops,
            RouteDetourVerdict(
                status: healthyStatus,
                summary: dominantCarrier?.rawValue ?? viaCountries.joined(separator: " -> "),
                detourRatio: ratio,
                directKm: directKm,
                pathKm: pathKm,
                physicsGuarded: false,
                carrierLine: dominantCarrier?.rawValue,
                viaCountries: viaCountries
            )
        )
    }

    private static func inferDominantCarrier(from hops: [TracerouteHop]) -> CarrierLineKind? {
        var matched: [CarrierLineKind] = []
        for hop in hops where !hop.isSilent && !hop.isPrivateOrFakeIP {
            if let hit = classify(ip: hop.ip, asn: hop.asn, org: hop.org) {
                matched.append(hit.carrier)
            }
        }
        if let premium = matched.first(where: \.isPremiumLine) {
            return premium
        }
        return matched.first(where: { $0 == .ct163 || $0 == .cu4837 || $0 == .cmi }) ?? matched.first
    }

    // MARK: - Bitmask & Byte Helpers

    private static func ipv4(_ a: UInt8, _ b: UInt8, _ c: UInt8, _ d: UInt8) -> UInt32 {
        (UInt32(a) << 24) | (UInt32(b) << 16) | (UInt32(c) << 8) | UInt32(d)
    }

    private static func matchesIPv4(_ ip: UInt32, network: UInt32, prefix: Int) -> Bool {
        if prefix <= 0 { return true }
        if prefix >= 32 { return ip == network }
        let mask = UInt32.max << UInt32(32 - prefix)
        return (ip & mask) == (network & mask)
    }

    private static func matchesIPv6Prefix(_ ip: [UInt8], prefixBytes: [UInt8], prefixLength: Int) -> Bool {
        guard ip.count == 16 else { return false }
        let fullBytes = prefixLength / 8
        let remBits = prefixLength % 8
        guard prefixBytes.count >= fullBytes + (remBits > 0 ? 1 : 0) else { return false }
        for i in 0..<fullBytes {
            if ip[i] != prefixBytes[i] { return false }
        }
        if remBits > 0 {
            let mask = UInt8(0xFF) << UInt8(8 - remBits)
            if (ip[fullBytes] & mask) != (prefixBytes[fullBytes] & mask) { return false }
        }
        return true
    }

    private static func isValidCoordinate(lat: Double, lon: Double) -> Bool {
        lat.isFinite && lon.isFinite && (-90.0...90.0).contains(lat) && (-180.0...180.0).contains(lon)
    }

    private static func stringFromCCharBuffer(_ buf: [CChar]) -> String {
        let bytes = buf.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }
}

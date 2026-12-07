public import Foundation

// MARK: - Categorized, User-Customizable Probe Target Catalog (Zero Hardcoded Enum Lock-In)

public enum ProbeCategory: String, CaseIterable, Codable, Sendable, Equatable, Hashable, Identifiable {
    case ai
    case dev
    case general
    case custom

    public var id: String { rawValue }
}

public enum ProbeCategoryFilter: String, CaseIterable, Sendable, Equatable, Hashable, Identifiable {
    case all
    case ai
    case dev
    case general
    case custom

    public var id: String { rawValue }

    public func matches(_ category: ProbeCategory) -> Bool {
        switch self {
        case .all: return true
        case .ai: return category == .ai
        case .dev: return category == .dev
        case .general: return category == .general
        case .custom: return category == .custom
        }
    }
}

public enum ProbeResponseExpectation: String, Codable, Sendable, Equatable, Hashable {
    /// Expects HTTP 204 or 2xx/3xx (e.g. connectivitycheck / googleapis generate_204).
    case status204OrOK
    /// Expects API endpoint reachability: 2xx/3xx/400/401/404/405/429 are reachable; 403/451 indicate geo/WAF block.
    case apiReachable
    /// General HTTPS website: any 2xx/3xx/401/404/405 response proves reachability; 403/451 indicate block.
    case websiteReachable
}

public struct ProbeTarget: Codable, Sendable, Equatable, Hashable, Identifiable {
    public let id: String
    public var name: String
    public var urlString: String
    public var category: ProbeCategory
    public var expectation: ProbeResponseExpectation
    public var isEnabled: Bool
    public let isBuiltIn: Bool

    public init(
        id: String,
        name: String,
        urlString: String,
        category: ProbeCategory,
        expectation: ProbeResponseExpectation = .websiteReachable,
        isEnabled: Bool = true,
        isBuiltIn: Bool = false
    ) {
        self.id = id
        self.name = name
        self.urlString = urlString
        self.category = category
        self.expectation = expectation
        self.isEnabled = isEnabled
        self.isBuiltIn = isBuiltIn
    }

    public var hostLabel: String {
        URL(string: urlString)?.host?.lowercased() ?? urlString
    }

    public var validatedHTTPSURL: URL? {
        Self.validateHTTPSURLString(urlString)
    }

    public static func validateHTTPSURLString(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let normalized = trimmed.contains("://") ? trimmed : "https://\(trimmed)"
        guard let url = URL(string: normalized),
              url.scheme?.lowercased() == "https",
              let host = url.host?.trimmingCharacters(in: .whitespacesAndNewlines),
              !host.isEmpty,
              host.contains("."),
              !host.contains(where: { $0.isWhitespace })
        else {
            return nil
        }
        return url
    }
}

public enum ProbeTargetPresets {
    public static let builtInTargets: [ProbeTarget] = [
        // AI Services (Default enabled)
        ProbeTarget(
            id: "builtin.google",
            name: "Google",
            urlString: "https://www.googleapis.com/generate_204",
            category: .ai,
            expectation: .status204OrOK,
            isEnabled: true,
            isBuiltIn: true
        ),
        ProbeTarget(
            id: "builtin.antigravity",
            name: "Antigravity",
            urlString: "https://antigravity.google/",
            category: .ai,
            expectation: .websiteReachable,
            isEnabled: true,
            isBuiltIn: true
        ),
        ProbeTarget(
            id: "builtin.gpt",
            name: "ChatGPT / OpenAI",
            urlString: "https://api.openai.com/v1/models",
            category: .ai,
            expectation: .apiReachable,
            isEnabled: true,
            isBuiltIn: true
        ),
        ProbeTarget(
            id: "builtin.claude",
            name: "Claude / Anthropic",
            urlString: "https://api.anthropic.com/v1/messages",
            category: .ai,
            expectation: .apiReachable,
            isEnabled: true,
            isBuiltIn: true
        ),
        ProbeTarget(
            id: "builtin.gemini",
            name: "Gemini API",
            urlString: "https://generativelanguage.googleapis.com/",
            category: .ai,
            expectation: .apiReachable,
            isEnabled: false,
            isBuiltIn: true
        ),
        ProbeTarget(
            id: "builtin.perplexity",
            name: "Perplexity",
            urlString: "https://api.perplexity.ai/",
            category: .ai,
            expectation: .apiReachable,
            isEnabled: false,
            isBuiltIn: true
        ),
        // Dev Platforms (Selectable presets)
        ProbeTarget(
            id: "builtin.github",
            name: "GitHub",
            urlString: "https://api.github.com/",
            category: .dev,
            expectation: .apiReachable,
            isEnabled: true,
            isBuiltIn: true
        ),
        ProbeTarget(
            id: "builtin.huggingface",
            name: "Hugging Face",
            urlString: "https://huggingface.co/",
            category: .dev,
            expectation: .websiteReachable,
            isEnabled: false,
            isBuiltIn: true
        ),
        ProbeTarget(
            id: "builtin.npm",
            name: "npm Registry",
            urlString: "https://registry.npmjs.org/",
            category: .dev,
            expectation: .websiteReachable,
            isEnabled: false,
            isBuiltIn: true
        ),
        // General Connectivity (Selectable presets)
        ProbeTarget(
            id: "builtin.cloudflare",
            name: "Cloudflare",
            urlString: "https://cloudflare.com/cdn-cgi/trace",
            category: .general,
            expectation: .websiteReachable,
            isEnabled: false,
            isBuiltIn: true
        ),
        ProbeTarget(
            id: "builtin.youtube",
            name: "YouTube",
            urlString: "https://www.youtube.com/generate_204",
            category: .general,
            expectation: .status204OrOK,
            isEnabled: false,
            isBuiltIn: true
        )
    ]

    /// Reconciles persisted targets with built-in catalog so newly added presets appear cleanly
    /// while preserving every user toggle and custom target.
    public static func reconciled(_ stored: [ProbeTarget]?) -> [ProbeTarget] {
        guard let stored, !stored.isEmpty else {
            return builtInTargets
        }
        var seenIDs = Set<String>()
        var result: [ProbeTarget] = []
        for item in stored where !seenIDs.contains(item.id) {
            seenIDs.insert(item.id)
            result.append(item)
        }
        for preset in builtInTargets where !seenIDs.contains(preset.id) {
            seenIDs.insert(preset.id)
            result.append(preset)
        }
        return result
    }
}

// MARK: - Probe Sample & Status

public enum ProbeTargetStatus: String, Codable, Sendable, Equatable, Hashable {
    case ok
    case highLatency
    case restricted
    case unreachable

    public var isHealthyOrDegradedReachable: Bool {
        switch self {
        case .ok, .highLatency: return true
        case .restricted, .unreachable: return false
        }
    }
}

public struct ProbeTargetSample: Codable, Sendable, Equatable, Hashable, Identifiable {
    public let id: UUID
    public let targetID: String
    public let status: ProbeTargetStatus
    public let latencyMs: Int?
    public let httpStatusCode: Int?
    /// Exact human-readable outcome / failure reason (never dropped from UI).
    public let detail: String?
    public let timestamp: Date

    public init(
        id: UUID = UUID(),
        targetID: String,
        status: ProbeTargetStatus,
        latencyMs: Int? = nil,
        httpStatusCode: Int? = nil,
        detail: String? = nil,
        timestamp: Date = Date()
    ) {
        self.id = id
        self.targetID = targetID
        self.status = status
        self.latencyMs = latencyMs.map { max(1, $0) }
        self.httpStatusCode = httpStatusCode
        self.detail = detail
        self.timestamp = timestamp
    }
}

// MARK: - Multi-Hop Route / Link Path Snapshot (Local NIC -> TUN/Proxy -> VPN Egress -> Edge POP)

public enum ProxyLinkTopologyKind: String, Codable, Sendable, Equatable, Hashable {
    /// Local app routes explicitly into a local loopback proxy daemon (e.g. Clash/Mihomo/Surge on 127.0.0.1).
    case localLoopbackProxy
    /// Local app routes into a remote / LAN proxy server (e.g. bypass router or LAN gateway).
    case remoteProxyServer
    /// Direct routing mode with an active macOS TUN / VPN virtual interface (`utun*` / `ipsec*`).
    case transparentTUNOrVPN
    /// Direct routing mode with macOS system proxy configured.
    case systemProxyTransparent
    /// Direct routing mode over physical LAN interface with no detected TUN or system proxy.
    case directPhysicalNetwork
}

public struct RouteHopSnapshot: Codable, Sendable, Equatable, Hashable, Identifiable {
    public let id: String
    public let index: Int
    public let role: String
    public let title: String
    public let subtitle: String
    public let latencyMs: Int?
    public let severity: ProxySentinelSeverity

    public init(
        id: String,
        index: Int,
        role: String,
        title: String,
        subtitle: String,
        latencyMs: Int? = nil,
        severity: ProxySentinelSeverity
    ) {
        self.id = id
        self.index = index
        self.role = role
        self.title = title
        self.subtitle = subtitle
        self.latencyMs = latencyMs
        self.severity = severity
    }
}

public struct ProxyRoutePathSnapshot: Codable, Sendable, Equatable, Hashable {
    public let topology: ProxyLinkTopologyKind
    public let physicalInterfaces: [String]
    public let activeTunnelInterfaces: [String]
    public let proxyHandoffLabel: String
    public let localHandoffLatencyMs: Int?
    public let egressCountryCode: String?
    public let egressCity: String?
    public let egressASNOrg: String?
    public let egressMaskedIP: String?
    public let edgeColoCode: String?
    public let tlsVersion: String?
    public let httpProtocol: String?
    public let warpStatus: String?
    public let edgeLatencyMs: Int?
    public let hops: [RouteHopSnapshot]
    public let checkedAt: Date

    public init(
        topology: ProxyLinkTopologyKind,
        physicalInterfaces: [String],
        activeTunnelInterfaces: [String],
        proxyHandoffLabel: String,
        localHandoffLatencyMs: Int?,
        egressCountryCode: String?,
        egressCity: String?,
        egressASNOrg: String?,
        egressMaskedIP: String?,
        edgeColoCode: String?,
        tlsVersion: String?,
        httpProtocol: String?,
        warpStatus: String?,
        edgeLatencyMs: Int?,
        hops: [RouteHopSnapshot],
        checkedAt: Date = Date()
    ) {
        self.topology = topology
        self.physicalInterfaces = physicalInterfaces
        self.activeTunnelInterfaces = activeTunnelInterfaces
        self.proxyHandoffLabel = proxyHandoffLabel
        self.localHandoffLatencyMs = localHandoffLatencyMs
        self.egressCountryCode = egressCountryCode
        self.egressCity = egressCity
        self.egressASNOrg = egressASNOrg
        self.egressMaskedIP = egressMaskedIP
        self.edgeColoCode = edgeColoCode
        self.tlsVersion = tlsVersion
        self.httpProtocol = httpProtocol
        self.warpStatus = warpStatus
        self.edgeLatencyMs = edgeLatencyMs
        self.hops = hops
        self.checkedAt = checkedAt
    }
}

// MARK: - Real Hop-by-Hop Route Tracing Domain Models

public enum RouteTraceTargetKind: Codable, Sendable, Equatable, Hashable {
    case vpnEgress
    case proxyHost(String)
    case probeTarget(String)
}

public struct TracerouteHop: Identifiable, Codable, Sendable, Equatable, Hashable {
    public var id: Int { hop }

    public let hop: Int
    public let ip: String?
    public let rttMs: Double?
    public let deltaRttMs: Double?
    public let lossPercent: Int
    public let asn: String?
    public let org: String?
    public let location: String?
    public let countryCode: String?
    public let latitude: Double?
    public let longitude: Double?
    public let carrierTag: String?
    public let rdns: String?
    public let isDetour: Bool
    public let isSilent: Bool
    public let isPrivateOrFakeIP: Bool
    public let isBottleneck: Bool

    public init(
        hop: Int,
        ip: String? = nil,
        rttMs: Double? = nil,
        deltaRttMs: Double? = nil,
        lossPercent: Int = 0,
        asn: String? = nil,
        org: String? = nil,
        location: String? = nil,
        countryCode: String? = nil,
        latitude: Double? = nil,
        longitude: Double? = nil,
        carrierTag: String? = nil,
        rdns: String? = nil,
        isDetour: Bool = false,
        isSilent: Bool = false,
        isPrivateOrFakeIP: Bool = false,
        isBottleneck: Bool = false
    ) {
        self.hop = max(1, hop)
        self.ip = ip
        self.rttMs = rttMs
        self.deltaRttMs = deltaRttMs
        self.lossPercent = min(100, max(0, lossPercent))
        self.asn = asn
        self.org = org
        self.location = location
        self.countryCode = countryCode
        self.latitude = latitude
        self.longitude = longitude
        self.carrierTag = carrierTag
        self.rdns = rdns
        self.isDetour = isDetour
        self.isSilent = isSilent
        self.isPrivateOrFakeIP = isPrivateOrFakeIP
        self.isBottleneck = isBottleneck
    }
}

public enum RouteDetourStatus: String, Codable, Sendable, Equatable, Hashable {
    case directOptimal
    case directStandard
    case detourDetected
    case egressRestricted
    case tunEncapsulated
    case blocked
    case inconclusive
    case failed
}

public struct RouteDetourVerdict: Codable, Sendable, Equatable, Hashable {
    public let status: RouteDetourStatus
    public let summary: String
    public let detourRatio: Double?
    public let directKm: Double?
    public let pathKm: Double?
    public let physicsGuarded: Bool
    public let carrierLine: String?
    public let viaCountries: [String]

    public init(
        status: RouteDetourStatus,
        summary: String = "",
        detourRatio: Double? = nil,
        directKm: Double? = nil,
        pathKm: Double? = nil,
        physicsGuarded: Bool = false,
        carrierLine: String? = nil,
        viaCountries: [String] = []
    ) {
        self.status = status
        self.summary = summary
        self.detourRatio = detourRatio
        self.directKm = directKm
        self.pathKm = pathKm
        self.physicsGuarded = physicsGuarded
        self.carrierLine = carrierLine
        self.viaCountries = viaCountries
    }
}

public enum RouteTraceEarlyStopReason: String, Codable, Sendable, Equatable, Hashable {
    case fakeIPHop
    case consecutiveSilentHops
    case targetReached
    case timeBudgetExceeded
    case cancelled
}

public struct RouteTraceReport: Codable, Sendable, Equatable, Hashable {
    public let targetKind: RouteTraceTargetKind
    public let targetDisplay: String
    public let resolvedIP: String?
    public let hops: [TracerouteHop]
    public let verdict: RouteDetourVerdict
    public let earlyStoppedReason: RouteTraceEarlyStopReason?
    public let isPartial: Bool
    public let capturedAt: Date

    public init(
        targetKind: RouteTraceTargetKind,
        targetDisplay: String,
        resolvedIP: String? = nil,
        hops: [TracerouteHop] = [],
        verdict: RouteDetourVerdict,
        earlyStoppedReason: RouteTraceEarlyStopReason? = nil,
        isPartial: Bool = false,
        capturedAt: Date = Date()
    ) {
        self.targetKind = targetKind
        self.targetDisplay = targetDisplay
        self.resolvedIP = resolvedIP
        self.hops = hops
        self.verdict = verdict
        self.earlyStoppedReason = earlyStoppedReason
        self.isPartial = isPartial
        self.capturedAt = capturedAt
    }

    /// Returns a persistence-safe copy with any matching plaintext egress IP masked.
    public func redactedForDisk(maskedIP: String?) -> RouteTraceReport {
        guard let resolvedIP, !resolvedIP.isEmpty, let maskedIP, !maskedIP.isEmpty else {
            return self
        }
        let cleanHops = hops.map { hop in
            guard hop.ip == resolvedIP else { return hop }
            return TracerouteHop(
                hop: hop.hop,
                ip: maskedIP,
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
                isDetour: hop.isDetour,
                isSilent: hop.isSilent,
                isPrivateOrFakeIP: hop.isPrivateOrFakeIP,
                isBottleneck: hop.isBottleneck
            )
        }
        return RouteTraceReport(
            targetKind: targetKind,
            targetDisplay: targetDisplay == resolvedIP ? maskedIP : targetDisplay,
            resolvedIP: maskedIP,
            hops: cleanHops,
            verdict: verdict,
            earlyStoppedReason: earlyStoppedReason,
            isPartial: isPartial,
            capturedAt: capturedAt
        )
    }
}

// MARK: - Egress Identity, Timezone Alignment & Anti-False-Green Leak Sentinel Models

public enum ProxySentinelSeverity: String, Codable, Sendable, Equatable, Hashable {
    case healthy
    case warning
    case critical
    case neutral
}

public struct ProxyEgressIdentity: Codable, Sendable, Equatable, Hashable {
    /// Masked representation safe for disk persistence and default UI display (e.g. "203.0.•••.•••").
    public let maskedIP: String
    public let countryCode: String?
    public let city: String?
    public let organization: String?
    public let timezoneID: String?
    public let latencyMs: Int?
    public let checkedAt: Date

    public init(
        maskedIP: String,
        countryCode: String? = nil,
        city: String? = nil,
        organization: String? = nil,
        timezoneID: String? = nil,
        latencyMs: Int? = nil,
        checkedAt: Date = Date()
    ) {
        self.maskedIP = maskedIP
        self.countryCode = countryCode
        self.city = city
        self.organization = organization
        self.timezoneID = timezoneID
        self.latencyMs = latencyMs
        self.checkedAt = checkedAt
    }

    public var locationSummary: String {
        var parts: [String] = []
        if let city, !city.isEmpty {
            parts.append(city)
        }
        if let organization, !organization.isEmpty {
            parts.append(organization)
        }
        return parts.joined(separator: " · ")
    }
}

public enum TimezoneAlignmentStatus: Codable, Sendable, Equatable, Hashable {
    /// No egress timezone has been probed yet (never vacuously true / never green).
    case untested
    /// Local macOS timezone UTC offset matches the verified egress IP timezone UTC offset.
    case aligned
    /// Local macOS timezone differs from the verified egress IP timezone by `deltaHours`.
    case mismatched(deltaHours: Int)
    /// Egress probe returned an unrecognized or missing timezone identifier.
    case unavailable

    public var isMismatched: Bool {
        if case .mismatched = self { return true }
        return false
    }
}

public struct TimezoneAlignmentReport: Codable, Sendable, Equatable, Hashable {
    public let localTimezoneID: String
    public let localOffsetSeconds: Int
    public let egressTimezoneID: String?
    public let egressOffsetSeconds: Int?
    public let deltaHours: Int?
    public let status: TimezoneAlignmentStatus

    public init(
        localTimezoneID: String,
        localOffsetSeconds: Int,
        egressTimezoneID: String?,
        egressOffsetSeconds: Int?,
        deltaHours: Int?,
        status: TimezoneAlignmentStatus
    ) {
        self.localTimezoneID = localTimezoneID
        self.localOffsetSeconds = localOffsetSeconds
        self.egressTimezoneID = egressTimezoneID
        self.egressOffsetSeconds = egressOffsetSeconds
        self.deltaHours = deltaHours
        self.status = status
    }

    public static func evaluate(
        localTimeZone: TimeZone = .current,
        egressTimezoneID: String?,
        hasVerifiedEgress: Bool = true,
        at now: Date = Date()
    ) -> TimezoneAlignmentReport {
        let localOffset = localTimeZone.secondsFromGMT(for: now)
        guard hasVerifiedEgress else {
            return TimezoneAlignmentReport(
                localTimezoneID: localTimeZone.identifier,
                localOffsetSeconds: localOffset,
                egressTimezoneID: nil,
                egressOffsetSeconds: nil,
                deltaHours: nil,
                status: .untested
            )
        }
        guard let egressID = egressTimezoneID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !egressID.isEmpty,
              let egressTZ = TimeZone(identifier: egressID)
        else {
            return TimezoneAlignmentReport(
                localTimezoneID: localTimeZone.identifier,
                localOffsetSeconds: localOffset,
                egressTimezoneID: egressTimezoneID,
                egressOffsetSeconds: nil,
                deltaHours: nil,
                status: .unavailable
            )
        }
        let egressOffset = egressTZ.secondsFromGMT(for: now)
        let diffSeconds = abs(localOffset - egressOffset)
        let deltaHours = Int((Double(diffSeconds) / 3600.0).rounded())
        let status: TimezoneAlignmentStatus = (diffSeconds == 0) ? .aligned : .mismatched(deltaHours: max(1, deltaHours))
        return TimezoneAlignmentReport(
            localTimezoneID: localTimeZone.identifier,
            localOffsetSeconds: localOffset,
            egressTimezoneID: egressTZ.identifier,
            egressOffsetSeconds: egressOffset,
            deltaHours: deltaHours,
            status: status
        )
    }

    public static func formatUTCOffset(_ seconds: Int) -> String {
        let sign = seconds >= 0 ? "+" : "-"
        let absSec = abs(seconds)
        let hours = absSec / 3600
        let mins = (absSec % 3600) / 60
        if mins == 0 {
            return "UTC\(sign)\(hours)"
        }
        return String(format: "UTC%@%d:%02d", sign, hours, mins)
    }

    public static func formatClockTime(offsetSeconds: Int, at date: Date) -> String {
        guard let tz = TimeZone(secondsFromGMT: offsetSeconds) else { return "—" }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = tz
        let comps = cal.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", comps.hour ?? 0, comps.minute ?? 0)
    }
}

public enum IPv6LeakStatus: Codable, Sendable, Equatable, Hashable {
    case untested
    /// 0ms passive NIC check observed no global IPv6 on local interfaces; active probe is still required for green.
    case passiveNoLocalIPv6
    /// Active probe confirmed direct IPv6 cannot bypass the proxy tunnel.
    case verifiedClean
    /// Local interface carries a global routable IPv6 address (passive 0ms check; active verification recommended).
    case localInterfaceExposed
    /// Confirmed active direct IPv6 egress bypassing the proxy tunnel.
    case leaked(maskedIPv6: String)
    /// Active IPv6 verification timed out or encountered an unexpected error (never emits false green).
    case inconclusive(String)
    /// Local proxy is unreachable; remote audit paused fail-closed.
    case unavailable

    public var isLeaked: Bool {
        if case .leaked = self { return true }
        return false
    }

    public var isVerifiedClean: Bool {
        self == .verifiedClean
    }

    private enum CodingKeys: String, CodingKey {
        case untested
        case passiveNoLocalIPv6
        case verifiedClean
        case clean
        case localInterfaceExposed
        case leaked
        case inconclusive
        case unavailable
    }

    private enum LeakedKeys: String, CodingKey {
        case maskedIPv6
    }

    private enum PositionalKeys: String, CodingKey {
        case _0
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if c.contains(.untested) {
            self = .untested
        } else if c.contains(.passiveNoLocalIPv6) || c.contains(.clean) {
            // Legacy `.clean` decodes fail-closed to `.passiveNoLocalIPv6` so stale false-greens never stay green.
            self = .passiveNoLocalIPv6
        } else if c.contains(.verifiedClean) {
            self = .verifiedClean
        } else if c.contains(.localInterfaceExposed) {
            self = .localInterfaceExposed
        } else if c.contains(.leaked) {
            let sub = try c.nestedContainer(keyedBy: LeakedKeys.self, forKey: .leaked)
            let masked = try sub.decodeIfPresent(String.self, forKey: .maskedIPv6) ?? "•••"
            self = .leaked(maskedIPv6: masked)
        } else if c.contains(.inconclusive) {
            let sub = try c.nestedContainer(keyedBy: PositionalKeys.self, forKey: .inconclusive)
            let reason = try sub.decodeIfPresent(String.self, forKey: ._0) ?? ""
            self = .inconclusive(reason)
        } else if c.contains(.unavailable) {
            self = .unavailable
        } else {
            self = .untested
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .untested:
            _ = c.nestedContainer(keyedBy: PositionalKeys.self, forKey: .untested)
        case .passiveNoLocalIPv6:
            _ = c.nestedContainer(keyedBy: PositionalKeys.self, forKey: .passiveNoLocalIPv6)
        case .verifiedClean:
            _ = c.nestedContainer(keyedBy: PositionalKeys.self, forKey: .verifiedClean)
        case .localInterfaceExposed:
            _ = c.nestedContainer(keyedBy: PositionalKeys.self, forKey: .localInterfaceExposed)
        case .leaked(let maskedIPv6):
            var sub = c.nestedContainer(keyedBy: LeakedKeys.self, forKey: .leaked)
            try sub.encode(maskedIPv6, forKey: .maskedIPv6)
        case .inconclusive(let reason):
            var sub = c.nestedContainer(keyedBy: PositionalKeys.self, forKey: .inconclusive)
            try sub.encode(reason, forKey: ._0)
        case .unavailable:
            _ = c.nestedContainer(keyedBy: PositionalKeys.self, forKey: .unavailable)
        }
    }
}

/// Canonical egress region policy shared across Core truth reduction and Infra diagnostics.
public enum ProxyEgressRegionPolicy {
    /// Egress regions that always fail closed (e.g., CN indicates direct leak or domestic egress).
    public static let hardBlockedRegionCodes: Set<String> = [
        "CN"
    ]

    /// Restricted regions that must never be excused as healthy overseas transparent tunnel exits.
    public static let restrictedRegionCodes: Set<String> = [
        "CN", "HK", "MO", "RU", "BY", "CU", "IR", "KP", "SY"
    ]

    public static func normalizedCountryCode(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        return trimmed.isEmpty ? nil : trimmed
    }

    public static func isRestricted(_ raw: String?) -> Bool {
        guard let code = normalizedCountryCode(raw) else { return false }
        return restrictedRegionCodes.contains(code)
    }
}

public enum DualPathLeakStatus: Codable, Sendable, Equatable, Hashable {
    case untested
    case isolated(proxyCountry: String?, directCountry: String?)
    case leaked(sharedMaskedIP: String)
    case gatewayManaged(country: String?)
    case inconclusive(String)

    public var isLeaked: Bool {
        if case .leaked = self { return true }
        return false
    }

    public var isVerifiedIsolated: Bool {
        if case .isolated = self { return true }
        return false
    }

    public var isGatewayManaged: Bool {
        if case .gatewayManaged = self { return true }
        return false
    }

    private enum CodingKeys: String, CodingKey {
        case untested
        case isolated
        case leaked
        case gatewayManaged
        case sameExitTransparent
        case inconclusive
        case failed
    }

    private enum IsolatedKeys: String, CodingKey {
        case proxyCountry
        case directCountry
    }

    private enum LeakedKeys: String, CodingKey {
        case sharedMaskedIP
    }

    private enum GatewayKeys: String, CodingKey {
        case country
    }

    private enum PositionalKeys: String, CodingKey {
        case _0
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if c.contains(.untested) {
            self = .untested
        } else if c.contains(.isolated) {
            let sub = try c.nestedContainer(keyedBy: IsolatedKeys.self, forKey: .isolated)
            let p = try sub.decodeIfPresent(String.self, forKey: .proxyCountry)
            let d = try sub.decodeIfPresent(String.self, forKey: .directCountry)
            self = .isolated(proxyCountry: p, directCountry: d)
        } else if c.contains(.leaked) {
            let sub = try c.nestedContainer(keyedBy: LeakedKeys.self, forKey: .leaked)
            let shared = try sub.decodeIfPresent(String.self, forKey: .sharedMaskedIP) ?? "•••"
            self = .leaked(sharedMaskedIP: shared)
        } else if c.contains(.gatewayManaged) {
            let sub = try c.nestedContainer(keyedBy: GatewayKeys.self, forKey: .gatewayManaged)
            let country = try sub.decodeIfPresent(String.self, forKey: .country)
            self = .gatewayManaged(country: country)
        } else if c.contains(.sameExitTransparent) {
            let sub = try c.nestedContainer(keyedBy: GatewayKeys.self, forKey: .sameExitTransparent)
            let country = try sub.decodeIfPresent(String.self, forKey: .country)
            self = .gatewayManaged(country: country)
        } else if c.contains(.inconclusive) {
            let sub = try c.nestedContainer(keyedBy: PositionalKeys.self, forKey: .inconclusive)
            let reason = try sub.decodeIfPresent(String.self, forKey: ._0) ?? ""
            self = .inconclusive(reason)
        } else if c.contains(.failed) {
            let sub = try c.nestedContainer(keyedBy: PositionalKeys.self, forKey: .failed)
            let reason = try sub.decodeIfPresent(String.self, forKey: ._0) ?? ""
            self = .inconclusive(reason)
        } else {
            self = .untested
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .untested:
            _ = c.nestedContainer(keyedBy: PositionalKeys.self, forKey: .untested)
        case .isolated(let proxyCountry, let directCountry):
            var sub = c.nestedContainer(keyedBy: IsolatedKeys.self, forKey: .isolated)
            try sub.encodeIfPresent(proxyCountry, forKey: .proxyCountry)
            try sub.encodeIfPresent(directCountry, forKey: .directCountry)
        case .leaked(let sharedMaskedIP):
            var sub = c.nestedContainer(keyedBy: LeakedKeys.self, forKey: .leaked)
            try sub.encode(sharedMaskedIP, forKey: .sharedMaskedIP)
        case .gatewayManaged(let country):
            var sub = c.nestedContainer(keyedBy: GatewayKeys.self, forKey: .gatewayManaged)
            try sub.encodeIfPresent(country, forKey: .country)
        case .inconclusive(let reason):
            var sub = c.nestedContainer(keyedBy: PositionalKeys.self, forKey: .inconclusive)
            try sub.encode(reason, forKey: ._0)
        }
    }
}

public struct ProxyPolicyCheckSnapshot: Codable, Sendable, Equatable, Hashable {
    public let passedCount: Int
    public let totalCount: Int
    public let issues: [String]

    public init(passedCount: Int, totalCount: Int, issues: [String] = []) {
        self.passedCount = max(0, passedCount)
        self.totalCount = max(0, totalCount)
        self.issues = issues
    }

    public var isAllPassed: Bool {
        totalCount > 0 && passedCount == totalCount && issues.isEmpty
    }
}

// MARK: - Structured Localizable Sentinel Events

public enum ProxySentinelEventKind: Codable, Sendable, Equatable, Hashable {
    case sweepCompleted(reachableCount: Int, totalCount: Int, elapsedMs: Int, medianMs: Int?)
    case localProxyUnreachable(endpoint: String)
    case allTargetsUnreachable
    case targetsRestricted(targetNames: [String])
    case connectivityRecovered(elapsedMs: Int)
    case egressNodeDrifted(fromCountry: String, toCountry: String, maskedIP: String)
    case ipv6LeakDetected(maskedIPv6: String)
    case dualPathLeakDetected(sharedMaskedIP: String)
    case activeLeakAuditPassed
    case activeLeakAuditInconclusive(reason: String)
    case transparentModeDetected
    case routeDetourDetected(corridor: String, ratio: Double)
    case sweepFailed(reason: String)
    case routeTraceFailed(reason: String)
    case leakAuditFailed(reason: String)
    case legacyMessage(String)
}

public struct ProxySentinelEvent: Codable, Sendable, Equatable, Hashable, Identifiable {
    public let id: UUID
    public let timestamp: Date
    public let severity: ProxySentinelSeverity
    public let kind: ProxySentinelEventKind

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        severity: ProxySentinelSeverity,
        kind: ProxySentinelEventKind
    ) {
        self.id = id
        self.timestamp = timestamp
        self.severity = Self.sanitizedSeverity(severity, for: kind)
        self.kind = kind
    }

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        kind: ProxySentinelEventKind
    ) {
        self.id = id
        self.timestamp = timestamp
        self.severity = Self.defaultSeverity(for: kind)
        self.kind = kind
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case timestamp
        case severity
        case kind
        case message
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        self.timestamp = try c.decodeIfPresent(Date.self, forKey: .timestamp) ?? Date()
        let decodedKind: ProxySentinelEventKind
        if let kind = try c.decodeIfPresent(ProxySentinelEventKind.self, forKey: .kind) {
            decodedKind = kind
        } else if let legacyMsg = try c.decodeIfPresent(String.self, forKey: .message) {
            decodedKind = .legacyMessage(legacyMsg)
        } else {
            decodedKind = .legacyMessage("")
        }
        let decodedSeverity = try c.decodeIfPresent(ProxySentinelSeverity.self, forKey: .severity)
            ?? Self.defaultSeverity(for: decodedKind)
        self.kind = decodedKind
        self.severity = Self.sanitizedSeverity(decodedSeverity, for: decodedKind)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(timestamp, forKey: .timestamp)
        try c.encode(severity, forKey: .severity)
        try c.encode(kind, forKey: .kind)
    }

    public static func defaultSeverity(for kind: ProxySentinelEventKind) -> ProxySentinelSeverity {
        switch kind {
        case .sweepCompleted(let reachable, let total, _, _):
            guard total > 0 else { return .neutral }
            if reachable == total { return .healthy }
            if reachable == 0 { return .critical }
            return .warning
        case .localProxyUnreachable, .allTargetsUnreachable, .ipv6LeakDetected, .dualPathLeakDetected:
            return .critical
        case .targetsRestricted, .egressNodeDrifted, .routeDetourDetected, .sweepFailed, .routeTraceFailed, .leakAuditFailed, .activeLeakAuditInconclusive:
            return .warning
        case .connectivityRecovered, .activeLeakAuditPassed:
            return .healthy
        case .transparentModeDetected, .legacyMessage:
            return .neutral
        }
    }

    /// Prevents partial sweep results (e.g. 3/4 reachable) or failure events from ever being marked `.healthy`.
    private static func sanitizedSeverity(
        _ requested: ProxySentinelSeverity,
        for kind: ProxySentinelEventKind
    ) -> ProxySentinelSeverity {
        switch kind {
        case .sweepCompleted(let reachable, let total, _, _):
            if total <= 0 || reachable < total {
                return requested == .healthy ? (reachable == 0 && total > 0 ? .critical : .warning) : requested
            }
            return requested
        case .sweepFailed, .routeTraceFailed, .leakAuditFailed, .activeLeakAuditInconclusive,
             .localProxyUnreachable, .allTargetsUnreachable, .ipv6LeakDetected, .dualPathLeakDetected:
            return requested == .healthy ? defaultSeverity(for: kind) : requested
        default:
            return requested
        }
    }
}

// MARK: - Rolling History Store & Pure Statistical Aggregator

public enum ProxyMonitorTimeRange: String, CaseIterable, Codable, Sendable, Equatable, Hashable, Identifiable {
    case recent
    case hour1
    case hours24
    case days7

    public static let hour: ProxyMonitorTimeRange = .hour1
    public static let day: ProxyMonitorTimeRange = .hours24
    public static let week: ProxyMonitorTimeRange = .days7

    public static let recentSampleLimit: Int = 24

    public var id: String { rawValue }

    public var durationSeconds: TimeInterval {
        switch self {
        case .recent: return 0
        case .hour1: return 3_600
        case .hours24: return 86_400
        case .days7: return 604_800
        }
    }

    public var bucketCount: Int {
        switch self {
        case .recent: return Self.recentSampleLimit
        case .hour1: return 12
        case .hours24: return 12
        case .days7: return 14
        }
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.singleValueContainer()
        let raw = (try? c.decode(String.self)) ?? ""
        switch raw {
        case "recent": self = .recent
        case "hour1", "hour", "1h": self = .hour1
        case "hours24", "day", "24h": self = .hours24
        case "days7", "week", "7d": self = .days7
        default: self = .recent
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(rawValue)
    }
}

public struct ProxyLatencyChartPoint: Identifiable, Sendable, Equatable, Hashable {
    public let id: Int
    public let timestamp: Date
    public let axisLabel: String
    public let tooltipLabel: String
    public let latencyMs: Int?
    public let deltaFromP50Ms: Int?
    public let status: ProbeTargetStatus?
    public let sampleCount: Int
    public let httpStatusCode: Int?
    public let isLatest: Bool

    public init(
        id: Int,
        timestamp: Date = .distantPast,
        axisLabel: String,
        tooltipLabel: String,
        latencyMs: Int?,
        deltaFromP50Ms: Int? = nil,
        status: ProbeTargetStatus?,
        sampleCount: Int,
        httpStatusCode: Int? = nil,
        isLatest: Bool = false
    ) {
        self.id = id
        self.timestamp = timestamp
        self.axisLabel = axisLabel
        self.tooltipLabel = tooltipLabel
        self.latencyMs = latencyMs
        self.deltaFromP50Ms = deltaFromP50Ms
        self.status = status
        self.sampleCount = sampleCount
        self.httpStatusCode = httpStatusCode
        self.isLatest = isLatest
    }
}

public struct ProxyTargetMetricsSnapshot: Sendable, Equatable, Hashable {
    public let target: ProbeTarget
    public let range: ProxyMonitorTimeRange
    public let latest: ProbeTargetSample?
    public let p50Ms: Int?
    public let p95Ms: Int?
    public let jitterMs: Int?
    public let uptimePercent: Double?
    public let sampleCount: Int
    public let coverageSeconds: TimeInterval
    public let heatStrip: [ProbeTargetStatus?]
    public let chartPoints: [ProxyLatencyChartPoint]
    public let chartMaxMs: Int

    public init(
        target: ProbeTarget,
        range: ProxyMonitorTimeRange = .recent,
        latest: ProbeTargetSample?,
        p50Ms: Int?,
        p95Ms: Int?,
        jitterMs: Int?,
        uptimePercent: Double?,
        sampleCount: Int = 0,
        coverageSeconds: TimeInterval = 0,
        heatStrip: [ProbeTargetStatus?],
        chartPoints: [ProxyLatencyChartPoint],
        chartMaxMs: Int
    ) {
        self.target = target
        self.range = range
        self.latest = latest
        self.p50Ms = p50Ms
        self.p95Ms = p95Ms
        self.jitterMs = jitterMs
        self.uptimePercent = uptimePercent
        self.sampleCount = max(0, sampleCount)
        self.coverageSeconds = max(0, coverageSeconds)
        self.heatStrip = heatStrip
        self.chartPoints = chartPoints
        self.chartMaxMs = max(300, chartMaxMs)
    }
}

public struct ProxySentinelPersistedState: Codable, Sendable, Equatable {
    public static let maxSamplesPerTarget: Int = 400
    public static let maxEvents: Int = 40
    public static let retentionSeconds: TimeInterval = 7 * 86_400

    public var targets: [ProbeTarget]
    public var samplesByTargetID: [String: [ProbeTargetSample]]
    public var lastEgress: ProxyEgressIdentity?
    public var lastRoutePath: ProxyRoutePathSnapshot?
    public var lastPolicy: ProxyPolicyCheckSnapshot?
    public var lastIPv6Status: IPv6LeakStatus
    public var lastDualPathStatus: DualPathLeakStatus
    public var lastDirectMaskedIP: String?
    public var lastDriftSummary: String?
    public var lastSweepDurationMs: Int?
    public var lastSweepAt: Date?
    public var alertOnTimezoneMismatch: Bool
    public var events: [ProxySentinelEvent]

    public init(
        targets: [ProbeTarget] = ProbeTargetPresets.builtInTargets,
        samplesByTargetID: [String: [ProbeTargetSample]] = [:],
        lastEgress: ProxyEgressIdentity? = nil,
        lastRoutePath: ProxyRoutePathSnapshot? = nil,
        lastPolicy: ProxyPolicyCheckSnapshot? = nil,
        lastIPv6Status: IPv6LeakStatus = .untested,
        lastDualPathStatus: DualPathLeakStatus = .untested,
        lastDirectMaskedIP: String? = nil,
        lastDriftSummary: String? = nil,
        lastSweepDurationMs: Int? = nil,
        lastSweepAt: Date? = nil,
        alertOnTimezoneMismatch: Bool = false,
        events: [ProxySentinelEvent] = []
    ) {
        self.targets = ProbeTargetPresets.reconciled(targets)
        self.samplesByTargetID = samplesByTargetID
        self.lastEgress = lastEgress
        self.lastRoutePath = lastRoutePath
        self.lastPolicy = lastPolicy
        self.lastIPv6Status = lastIPv6Status
        self.lastDualPathStatus = lastDualPathStatus
        self.lastDirectMaskedIP = lastDirectMaskedIP
        self.lastDriftSummary = lastDriftSummary
        self.lastSweepDurationMs = lastSweepDurationMs
        self.lastSweepAt = lastSweepAt
        self.alertOnTimezoneMismatch = alertOnTimezoneMismatch
        self.events = events
    }

    private enum CodingKeys: String, CodingKey {
        case targets
        case samplesByTargetID
        case lastEgress
        case lastRoutePath
        case lastPolicy
        case lastIPv6Status
        case lastDualPathStatus
        case lastDirectMaskedIP
        case lastDriftSummary
        case lastSweepDurationMs
        case lastSweepAt
        case alertOnTimezoneMismatch
        case events
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let decodedTargets = try c.decodeIfPresent([ProbeTarget].self, forKey: .targets)
        self.targets = ProbeTargetPresets.reconciled(decodedTargets)
        self.samplesByTargetID = try c.decodeIfPresent([String: [ProbeTargetSample]].self, forKey: .samplesByTargetID) ?? [:]
        self.lastEgress = try c.decodeIfPresent(ProxyEgressIdentity.self, forKey: .lastEgress)
        self.lastRoutePath = try c.decodeIfPresent(ProxyRoutePathSnapshot.self, forKey: .lastRoutePath)
        self.lastPolicy = try c.decodeIfPresent(ProxyPolicyCheckSnapshot.self, forKey: .lastPolicy)
        self.lastIPv6Status = try c.decodeIfPresent(IPv6LeakStatus.self, forKey: .lastIPv6Status) ?? .untested
        self.lastDualPathStatus = try c.decodeIfPresent(DualPathLeakStatus.self, forKey: .lastDualPathStatus) ?? .untested
        self.lastDirectMaskedIP = try c.decodeIfPresent(String.self, forKey: .lastDirectMaskedIP)
        self.lastDriftSummary = try c.decodeIfPresent(String.self, forKey: .lastDriftSummary)
        self.lastSweepDurationMs = try c.decodeIfPresent(Int.self, forKey: .lastSweepDurationMs)
        self.lastSweepAt = try c.decodeIfPresent(Date.self, forKey: .lastSweepAt)
        self.alertOnTimezoneMismatch = try c.decodeIfPresent(Bool.self, forKey: .alertOnTimezoneMismatch) ?? false
        self.events = try c.decodeIfPresent([ProxySentinelEvent].self, forKey: .events) ?? []
    }

    public var enabledTargets: [ProbeTarget] {
        targets.filter(\.isEnabled)
    }

    public mutating func appendSample(_ sample: ProbeTargetSample, now: Date = Date()) {
        var list = samplesByTargetID[sample.targetID] ?? []
        list.append(sample)
        let cutoff = now.addingTimeInterval(-Self.retentionSeconds)
        list.removeAll { $0.timestamp < cutoff }
        if list.count > Self.maxSamplesPerTarget {
            list.removeFirst(list.count - Self.maxSamplesPerTarget)
        }
        samplesByTargetID[sample.targetID] = list
    }

    public mutating func appendEvent(_ event: ProxySentinelEvent) {
        events.insert(event, at: 0)
        if events.count > Self.maxEvents {
            events.removeLast(events.count - Self.maxEvents)
        }
    }

    public func samples(for targetID: String) -> [ProbeTargetSample] {
        samplesByTargetID[targetID] ?? []
    }

    public func latestSample(for targetID: String) -> ProbeTargetSample? {
        samplesByTargetID[targetID]?.last
    }
}

public enum ProxySentinelAggregator {
    public static func metrics(
        for target: ProbeTarget,
        samples: [ProbeTargetSample],
        range: ProxyMonitorTimeRange,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> ProxyTargetMetricsSnapshot {
        let sorted = samples.sorted { $0.timestamp < $1.timestamp }
        let latest = sorted.last

        let windowed: [ProbeTargetSample]
        switch range {
        case .recent:
            windowed = Array(sorted.suffix(ProxyMonitorTimeRange.recentSampleLimit))
        case .hour1, .hours24, .days7:
            let windowStart = now.addingTimeInterval(-range.durationSeconds)
            windowed = sorted.filter { $0.timestamp >= windowStart && $0.timestamp <= now }
        }

        let latencies = windowed.compactMap(\.latencyMs).sorted()
        let p50 = computePercentile(sortedValues: latencies, fraction: 0.50)
        let p95 = computePercentile(sortedValues: latencies, fraction: 0.95)
        let jitter = computeJitter(samples: windowed)
        let uptime: Double? = {
            guard !windowed.isEmpty else { return nil }
            let okCount = windowed.filter { $0.status.isHealthyOrDegradedReachable }.count
            return (Double(okCount) / Double(windowed.count)) * 100.0
        }()
        let coverageSeconds: TimeInterval = {
            guard windowed.count >= 2, let first = windowed.first, let last = windowed.last else {
                return 0
            }
            return max(0, last.timestamp.timeIntervalSince(first.timestamp))
        }()

        let heatStrip = computeHeatStrip(samples: sorted, now: now, slots: 12)
        let chartPoints = buildChartPoints(
            samples: windowed,
            range: range,
            now: now,
            p50Ms: p50,
            calendar: calendar
        )
        let maxPointLatency = chartPoints.compactMap(\.latencyMs).max() ?? 0
        let chartMaxMs = computeChartMaxMs(maxLatencyMs: maxPointLatency, p95Ms: p95)

        return ProxyTargetMetricsSnapshot(
            target: target,
            range: range,
            latest: latest,
            p50Ms: p50,
            p95Ms: p95,
            jitterMs: jitter,
            uptimePercent: uptime,
            sampleCount: windowed.count,
            coverageSeconds: coverageSeconds,
            heatStrip: heatStrip,
            chartPoints: chartPoints,
            chartMaxMs: chartMaxMs
        )
    }

    public static func computePercentile(sortedValues: [Int], fraction: Double) -> Int? {
        guard !sortedValues.isEmpty else { return nil }
        let idx = min(
            sortedValues.count - 1,
            max(0, Int(floor(Double(sortedValues.count - 1) * fraction)))
        )
        return sortedValues[idx]
    }

    public static func computeJitter(samples: [ProbeTargetSample]) -> Int? {
        let rtts = samples.compactMap(\.latencyMs)
        guard rtts.count >= 2 else { return nil }
        var totalDiff = 0
        for i in 1..<rtts.count {
            totalDiff += abs(rtts[i] - rtts[i - 1])
        }
        return Int((Double(totalDiff) / Double(rtts.count - 1)).rounded())
    }

    public static func computeChartMaxMs(maxLatencyMs: Int, p95Ms: Int?) -> Int {
        let peak = max(maxLatencyMs, p95Ms ?? 0)
        guard peak > 0 else { return 300 }
        let headroom = Double(peak) * 1.15
        return max(300, Int(ceil(headroom / 100.0)) * 100)
    }

    public static func computeHeatStrip(
        samples: [ProbeTargetSample],
        now: Date,
        slots: Int = 12
    ) -> [ProbeTargetStatus?] {
        guard slots > 0 else { return [] }
        guard !samples.isEmpty else {
            return Array(repeating: nil, count: slots)
        }
        let windowStart = now.addingTimeInterval(-86_400)
        let recent = samples.filter { $0.timestamp >= windowStart && $0.timestamp <= now }
        guard !recent.isEmpty else {
            return Array(repeating: nil, count: slots)
        }
        if recent.count <= slots {
            let pad = Array<ProbeTargetStatus?>(repeating: nil, count: slots - recent.count)
            return pad + recent.map { Optional($0.status) }
        }
        let step = 86_400.0 / Double(slots)
        var result: [ProbeTargetStatus?] = []
        result.reserveCapacity(slots)
        for slot in 0..<slots {
            let start = windowStart.addingTimeInterval(Double(slot) * step)
            let end = windowStart.addingTimeInterval(Double(slot + 1) * step)
            let inBucket = recent.filter {
                $0.timestamp >= start && (slot == slots - 1 ? $0.timestamp <= end : $0.timestamp < end)
            }
            result.append(worstStatus(in: inBucket))
        }
        return result
    }

    public static func worstStatus(in samples: [ProbeTargetSample]) -> ProbeTargetStatus? {
        guard !samples.isEmpty else { return nil }
        if samples.contains(where: { $0.status == .unreachable }) { return .unreachable }
        if samples.contains(where: { $0.status == .restricted }) { return .restricted }
        if samples.contains(where: { $0.status == .highLatency }) { return .highLatency }
        return .ok
    }

    public static func formatAxisLabel(
        date: Date,
        range: ProxyMonitorTimeRange,
        calendar: Calendar
    ) -> String {
        let comps = calendar.dateComponents([.month, .day, .hour, .minute], from: date)
        switch range {
        case .recent, .hour1, .hours24:
            return String(format: "%02d:%02d", comps.hour ?? 0, comps.minute ?? 0)
        case .days7:
            return String(format: "%02d/%02d", comps.month ?? 1, comps.day ?? 1)
        }
    }

    public static func formatTooltipLabel(
        date: Date,
        range: ProxyMonitorTimeRange,
        calendar: Calendar
    ) -> String {
        let comps = calendar.dateComponents([.month, .day, .hour, .minute, .second], from: date)
        switch range {
        case .recent:
            return String(format: "%02d:%02d:%02d", comps.hour ?? 0, comps.minute ?? 0, comps.second ?? 0)
        case .hour1, .hours24:
            return String(format: "%02d:%02d", comps.hour ?? 0, comps.minute ?? 0)
        case .days7:
            return String(format: "%02d/%02d %02d:00", comps.month ?? 1, comps.day ?? 1, comps.hour ?? 0)
        }
    }

    private static func buildChartPoints(
        samples: [ProbeTargetSample],
        range: ProxyMonitorTimeRange,
        now: Date,
        p50Ms: Int?,
        calendar: Calendar
    ) -> [ProxyLatencyChartPoint] {
        if range == .recent {
            let count = samples.count
            return samples.enumerated().map { idx, sample in
                let delta: Int? = {
                    guard let ms = sample.latencyMs, let p50Ms else { return nil }
                    return ms - p50Ms
                }()
                return ProxyLatencyChartPoint(
                    id: idx,
                    timestamp: sample.timestamp,
                    axisLabel: formatAxisLabel(date: sample.timestamp, range: range, calendar: calendar),
                    tooltipLabel: formatTooltipLabel(date: sample.timestamp, range: range, calendar: calendar),
                    latencyMs: sample.latencyMs,
                    deltaFromP50Ms: delta,
                    status: sample.status,
                    sampleCount: 1,
                    httpStatusCode: sample.httpStatusCode,
                    isLatest: idx == count - 1
                )
            }
        }

        let count = range.bucketCount
        let start = now.addingTimeInterval(-range.durationSeconds)
        let step = range.durationSeconds / Double(count)

        var points: [ProxyLatencyChartPoint] = []
        points.reserveCapacity(count)

        for idx in 0..<count {
            let bucketStart = start.addingTimeInterval(Double(idx) * step)
            let bucketEnd = start.addingTimeInterval(Double(idx + 1) * step)
            let inBucket = samples.filter {
                $0.timestamp >= bucketStart && (idx == count - 1 ? $0.timestamp <= bucketEnd : $0.timestamp < bucketEnd)
            }
            let axisLabel = formatAxisLabel(date: bucketEnd, range: range, calendar: calendar)
            let tooltipLabel = formatTooltipLabel(date: bucketEnd, range: range, calendar: calendar)
            let avgMs: Int? = {
                let rtts = inBucket.compactMap(\.latencyMs)
                guard !rtts.isEmpty else { return nil }
                return Int((Double(rtts.reduce(0, +)) / Double(rtts.count)).rounded())
            }()
            let delta: Int? = {
                guard let avgMs, let p50Ms else { return nil }
                return avgMs - p50Ms
            }()
            let latestStatus = inBucket.last?.httpStatusCode
            points.append(
                ProxyLatencyChartPoint(
                    id: idx,
                    timestamp: bucketEnd,
                    axisLabel: axisLabel,
                    tooltipLabel: tooltipLabel,
                    latencyMs: avgMs,
                    deltaFromP50Ms: delta,
                    status: worstStatus(in: inBucket),
                    sampleCount: inBucket.count,
                    httpStatusCode: latestStatus,
                    isLatest: idx == count - 1
                )
            )
        }
        return points
    }
}

// MARK: - Equatable Connectivity Workspace Snapshot (100x SwiftUI Render Isolation)

public struct ConnectivityCategoryChipSnapshot: Identifiable, Sendable, Equatable {
    public let id: ProbeCategoryFilter
    public let count: Int

    public nonisolated init(id: ProbeCategoryFilter, count: Int) {
        self.id = id
        self.count = count
    }
}

public struct ConnectivityTargetRowSnapshot: Identifiable, Sendable, Equatable {
    public let id: String
    public let target: ProbeTarget
    public let latest: ProbeTargetSample?
    /// Pre-sliced trailing latency series so rows never allocate inside SwiftUI `body`.
    public let sparklineValues: [Int?]
    public let isSelected: Bool
    public let isProbing: Bool

    public nonisolated init(
        id: String,
        target: ProbeTarget,
        latest: ProbeTargetSample?,
        sparklineValues: [Int?],
        isSelected: Bool,
        isProbing: Bool
    ) {
        self.id = id
        self.target = target
        self.latest = latest
        self.sparklineValues = sparklineValues
        self.isSelected = isSelected
        self.isProbing = isProbing
    }
}

/// Equality-guarded projection for Tab 01 (Connectivity / Ridgeline Open Sanctuary).
/// Isolates `ProxyAIServicesCardView` from unrelated route, leak, event, and sheet mutations.
public struct ConnectivityWorkspaceSnapshot: Sendable, Equatable {
    public static let filterRevealTargetThreshold: Int = 6

    public let selectedMetrics: ProxyTargetMetricsSnapshot?
    public let selectedTargetIsProbing: Bool
    public let selectedRange: ProxyMonitorTimeRange
    public let selectedCategory: ProbeCategoryFilter
    /// Progressive disclosure: show category filter chips ONLY when >= 6 targets span >= 2 non-empty categories.
    public let showCategoryFilters: Bool
    public let categoryChips: [ConnectivityCategoryChipSnapshot]
    public let rows: [ConnectivityTargetRowSnapshot]
    public let totalEnabledCount: Int
    public let isSweeping: Bool
    public let activeSweepRunID: UInt64
    public let probingTargetIDs: Set<String>

    public nonisolated init(
        selectedMetrics: ProxyTargetMetricsSnapshot?,
        selectedTargetIsProbing: Bool,
        selectedRange: ProxyMonitorTimeRange,
        selectedCategory: ProbeCategoryFilter,
        showCategoryFilters: Bool,
        categoryChips: [ConnectivityCategoryChipSnapshot],
        rows: [ConnectivityTargetRowSnapshot],
        totalEnabledCount: Int,
        isSweeping: Bool,
        activeSweepRunID: UInt64,
        probingTargetIDs: Set<String>
    ) {
        self.selectedMetrics = selectedMetrics
        self.selectedTargetIsProbing = selectedTargetIsProbing
        self.selectedRange = selectedRange
        self.selectedCategory = selectedCategory
        self.showCategoryFilters = showCategoryFilters
        self.categoryChips = categoryChips
        self.rows = rows
        self.totalEnabledCount = totalEnabledCount
        self.isSweeping = isSweeping
        self.activeSweepRunID = activeSweepRunID
        self.probingTargetIDs = probingTargetIDs
    }

    public nonisolated static func build(
        enabledTargets: [ProbeTarget],
        metricsByTargetID: [String: ProxyTargetMetricsSnapshot],
        selectedTargetID: String?,
        selectedCategory: ProbeCategoryFilter,
        selectedRange: ProxyMonitorTimeRange,
        probingTargetIDs: Set<String>,
        isSweeping: Bool,
        activeSweepRunID: UInt64
    ) -> ConnectivityWorkspaceSnapshot {
        let nonEmptyCategories = Set(enabledTargets.map(\.category))
        let showCategoryFilters = enabledTargets.count >= filterRevealTargetThreshold
            && nonEmptyCategories.count >= 2

        let effectiveCategory: ProbeCategoryFilter = showCategoryFilters ? selectedCategory : .all

        let categoryChips: [ConnectivityCategoryChipSnapshot]
        if showCategoryFilters {
            let candidates: [ProbeCategoryFilter] = [.all, .ai, .dev, .general, .custom]
            categoryChips = candidates.compactMap { filter in
                let count = filter == .all
                    ? enabledTargets.count
                    : enabledTargets.filter { filter.matches($0.category) }.count
                guard filter == .all || count > 0 else { return nil }
                return ConnectivityCategoryChipSnapshot(id: filter, count: count)
            }
        } else {
            categoryChips = []
        }

        let visibleTargets = enabledTargets.filter { effectiveCategory.matches($0.category) }
        let resolvedSelectedTarget: ProbeTarget? = {
            if let id = selectedTargetID, let match = visibleTargets.first(where: { $0.id == id }) {
                return match
            }
            return visibleTargets.first
        }()
        let resolvedSelectedID = resolvedSelectedTarget?.id

        var rows: [ConnectivityTargetRowSnapshot] = []
        rows.reserveCapacity(visibleTargets.count)
        for target in visibleTargets {
            let metrics = metricsByTargetID[target.id]
            let sparkline = metrics.map { Array($0.chartPoints.suffix(14).map(\.latencyMs)) } ?? []
            rows.append(
                ConnectivityTargetRowSnapshot(
                    id: target.id,
                    target: target,
                    latest: metrics?.latest,
                    sparklineValues: sparkline,
                    isSelected: target.id == resolvedSelectedID,
                    isProbing: probingTargetIDs.contains(target.id)
                )
            )
        }

        let selectedMetrics: ProxyTargetMetricsSnapshot? = resolvedSelectedTarget.map { target in
            if let cached = metricsByTargetID[target.id], cached.range == selectedRange {
                return cached
            }
            return ProxySentinelAggregator.metrics(for: target, samples: [], range: selectedRange)
        }

        return ConnectivityWorkspaceSnapshot(
            selectedMetrics: selectedMetrics,
            selectedTargetIsProbing: resolvedSelectedID.map { probingTargetIDs.contains($0) } ?? false,
            selectedRange: selectedRange,
            selectedCategory: effectiveCategory,
            showCategoryFilters: showCategoryFilters,
            categoryChips: categoryChips,
            rows: rows,
            totalEnabledCount: enabledTargets.count,
            isSweeping: isSweeping,
            activeSweepRunID: activeSweepRunID,
            probingTargetIDs: probingTargetIDs
        )
    }
}

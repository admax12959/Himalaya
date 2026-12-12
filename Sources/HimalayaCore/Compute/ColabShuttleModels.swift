public import Foundation

// MARK: - Internal Parsing Helpers

private func shuttleTrimmed(_ raw: String?) -> String? {
    guard let t = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
    return t
}

private func shuttleFiniteDouble(_ raw: Any?) -> Double? {
    guard let val = (raw as? NSNumber)?.doubleValue, val.isFinite else { return nil }
    return val
}

private func shuttleBool(_ raw: Any?) -> Bool? {
    if let b = raw as? Bool { return b }
    if let n = raw as? NSNumber {
        // Distinguish real JSON booleans from numeric ints where possible, while tolerating 0/1 flags.
        return n.boolValue
    }
    return nil
}

private func shuttleInt(_ raw: Any?) -> Int? {
    if let i = raw as? Int { return i }
    if let n = raw as? NSNumber { return n.intValue }
    return nil
}

private func shuttleString(_ obj: [String: Any], _ keys: String...) -> String? {
    for key in keys {
        if let s = shuttleTrimmed(obj[key] as? String) { return s }
    }
    return nil
}

private func shuttleDouble(_ obj: [String: Any], _ keys: String...) -> Double? {
    for key in keys {
        if let v = shuttleFiniteDouble(obj[key]) { return v }
    }
    return nil
}

private func shuttleOptionalInt(_ obj: [String: Any], _ keys: String...) -> Int? {
    for key in keys {
        if let v = shuttleInt(obj[key]) { return v }
    }
    return nil
}

private func shuttleOptionalBool(_ obj: [String: Any], _ keys: String...) -> Bool? {
    for key in keys {
        if let v = shuttleBool(obj[key]) { return v }
    }
    return nil
}

// MARK: - Cross-Machine Shuttle Identity & Modes

/// Stable per-Mac device identity (`dev-<12hex>`) used for remote VM owner-lease fencing.
public struct ColabDeviceIdentity: Sendable, Equatable, Hashable, Codable {
    public let deviceID: String
    public let deviceName: String

    public init(deviceID: String, deviceName: String) {
        self.deviceID = deviceID.trimmingCharacters(in: .whitespacesAndNewlines)
        self.deviceName = deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Validates canonical `dev-<12 lowercase/uppercase hex>` device identifier format.
    public static func isValidDeviceID(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("dev-") else { return false }
        let hex = trimmed.dropFirst(4)
        guard hex.count == 12 else { return false }
        return hex.unicodeScalars.allSatisfy { scalar in
            (scalar >= "0" && scalar <= "9")
                || (scalar >= "a" && scalar <= "f")
                || (scalar >= "A" && scalar <= "F")
        }
    }

    /// Generates a fresh random `dev-<12hex>` identifier without touching disk or Keychain.
    public static func generateDeviceID() -> String {
        let random48 = UInt64.random(in: 0..<(UInt64(1) << 48))
        let hex = String(random48, radix: 16, uppercase: false)
        let padded = String(repeating: "0", count: max(0, 12 - hex.count)) + hex
        return "dev-\(padded)"
    }
}

/// Non-destructive local park mode for cross-machine GPU shuttle (Mode A).
public enum ColabShuttleParkMode: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    /// Suspend local SSH/guard while keeping lightweight remote kernel heartbeats active until another Mac takes over.
    case keepalive
    /// Gracefully park before sleep/offline with extended watchdog handoff grace and zero local keepalive timers.
    case offline
}

/// Remote atomic owner-lease operation mode sent to the VM control script.
public enum ColabShuttleClaimMode: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case inspectOnly = "inspect_only"
    case claimActive = "claim_active"
    case parkKeepalive = "parked_keepalive"
    case parkOffline = "detached_offline"
}

/// Persisted remote owner-lease lifecycle state stored on the Colab VM (`/tmp/himalaya/owner.json`).
public enum RemoteOwnerLeaseState: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case active = "active"
    case parkedKeepalive = "parked_keepalive"
    case detachedOffline = "detached_offline"
}

// MARK: - Remote Shuttle Truth Snapshots

/// Authoritative remote owner lease record used for monotonic epoch fencing across Macs.
public struct RemoteOwnerLease: Sendable, Equatable, Hashable, Codable {
    public let ownerDeviceID: String
    public let ownerDeviceName: String
    public let leaseEpoch: Int
    public let state: RemoteOwnerLeaseState
    public let updatedAtEpoch: TimeInterval
    public let serverNowEpoch: TimeInterval

    public init(
        ownerDeviceID: String,
        ownerDeviceName: String,
        leaseEpoch: Int,
        state: RemoteOwnerLeaseState,
        updatedAtEpoch: TimeInterval,
        serverNowEpoch: TimeInterval
    ) {
        self.ownerDeviceID = ownerDeviceID.trimmingCharacters(in: .whitespacesAndNewlines)
        self.ownerDeviceName = ownerDeviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        self.leaseEpoch = max(0, leaseEpoch)
        self.state = state
        self.updatedAtEpoch = updatedAtEpoch.isFinite ? max(0, updatedAtEpoch) : 0
        self.serverNowEpoch = serverNowEpoch.isFinite ? max(0, serverNowEpoch) : 0
    }

    public func isOwned(by deviceID: String) -> Bool {
        let normalized = deviceID.trimmingCharacters(in: .whitespacesAndNewlines)
        return !normalized.isEmpty && ownerDeviceID == normalized
    }

    public func isActiveOwner(_ deviceID: String) -> Bool {
        state == .active && isOwned(by: deviceID)
    }

    public var leaseAgeSeconds: TimeInterval {
        max(0, serverNowEpoch - updatedAtEpoch)
    }

    public static func parse(fromJSONObject obj: [String: Any]) -> RemoteOwnerLease? {
        guard let deviceID = shuttleString(obj, "owner_device_id", "ownerDeviceID", "device_id", "deviceID"),
              let rawState = shuttleString(obj, "state"),
              let state = RemoteOwnerLeaseState(rawValue: rawState)
        else {
            return nil
        }
        let deviceName = shuttleString(obj, "owner_device_name", "ownerDeviceName", "device_name", "deviceName") ?? ""
        let epoch = shuttleOptionalInt(obj, "lease_epoch", "leaseEpoch") ?? 0
        let updatedAt = shuttleDouble(obj, "updated_at_epoch", "updatedAtEpoch", "updated_at") ?? 0
        let serverNow = shuttleDouble(obj, "server_now_epoch", "serverNowEpoch", "server_now") ?? updatedAt
        return RemoteOwnerLease(
            ownerDeviceID: deviceID,
            ownerDeviceName: deviceName,
            leaseEpoch: epoch,
            state: state,
            updatedAtEpoch: updatedAt,
            serverNowEpoch: serverNow
        )
    }
}

/// Authoritative remote watchdog state inspected on the Colab VM.
public struct RemoteWatchdogSnapshot: Sendable, Equatable, Hashable, Codable {
    public let alive: Bool
    public let deadlineEpoch: TimeInterval?
    public let unlimited: Bool
    public let idleTimeoutSeconds: Int
    public let handoffGraceUntilEpoch: TimeInterval?

    public init(
        alive: Bool,
        deadlineEpoch: TimeInterval? = nil,
        unlimited: Bool = false,
        idleTimeoutSeconds: Int = 0,
        handoffGraceUntilEpoch: TimeInterval? = nil
    ) {
        self.alive = alive
        self.deadlineEpoch = deadlineEpoch.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        self.unlimited = unlimited
        self.idleTimeoutSeconds = max(0, idleTimeoutSeconds)
        self.handoffGraceUntilEpoch = handoffGraceUntilEpoch.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
    }

    public static func parse(fromJSONObject obj: [String: Any]) -> RemoteWatchdogSnapshot? {
        guard let alive = shuttleOptionalBool(obj, "alive", "is_alive", "isAlive") else { return nil }
        return RemoteWatchdogSnapshot(
            alive: alive,
            deadlineEpoch: shuttleDouble(obj, "deadline_epoch", "deadlineEpoch"),
            unlimited: shuttleOptionalBool(obj, "unlimited") ?? false,
            idleTimeoutSeconds: shuttleOptionalInt(obj, "idle_timeout_seconds", "idleTimeoutSeconds") ?? 0,
            handoffGraceUntilEpoch: shuttleDouble(obj, "handoff_grace_until_epoch", "handoffGraceUntilEpoch")
        )
    }
}

/// Authoritative remote Google Drive mount state inspected on the Colab VM.
public struct RemoteDriveSnapshot: Sendable, Equatable, Hashable, Codable {
    public let mounted: Bool
    public let mountPoint: String?
    public let myDrivePresent: Bool

    public init(mounted: Bool, mountPoint: String? = nil, myDrivePresent: Bool = false) {
        self.mounted = mounted
        self.mountPoint = shuttleTrimmed(mountPoint)
        self.myDrivePresent = myDrivePresent
    }

    /// Fail-closed check matching `ComputeDriveMountResult` semantics.
    public var isVerifiedMounted: Bool {
        mounted && myDrivePresent && mountPoint != nil
    }

    public static func parse(fromJSONObject obj: [String: Any]) -> RemoteDriveSnapshot? {
        guard let mounted = shuttleOptionalBool(obj, "mounted", "is_mounted", "isMounted") else { return nil }
        return RemoteDriveSnapshot(
            mounted: mounted,
            mountPoint: shuttleString(obj, "mount_point", "mountPoint"),
            myDrivePresent: shuttleOptionalBool(obj, "my_drive_present", "myDrivePresent") ?? false
        )
    }
}

/// Authoritative remote Cloudflare Quick Tunnel state inspected on the Colab VM.
/// Decodes legacy remote payloads containing `"is_named"` / `"isNamed"` losslessly by ignoring those fields.
public struct RemoteCloudflareSnapshot: Sendable, Equatable, Hashable, Codable {
    public let active: Bool
    public let pid: Int?
    public let publicURL: String?
    public let expiresAtEpoch: TimeInterval?
    public let remotePort: Int?

    public init(
        active: Bool,
        pid: Int? = nil,
        publicURL: String? = nil,
        expiresAtEpoch: TimeInterval? = nil,
        remotePort: Int? = nil
    ) {
        self.active = active
        self.pid = pid.flatMap { $0 > 0 ? $0 : nil }
        self.publicURL = shuttleTrimmed(publicURL)
        self.expiresAtEpoch = expiresAtEpoch.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        self.remotePort = remotePort.flatMap { ComputeDraftConfig.validatePort($0) == nil ? $0 : nil }
    }

    private enum CodingKeys: String, CodingKey {
        case active, pid, publicURL, expiresAtEpoch, remotePort
    }

    private enum LegacyCodingKeys: String, CodingKey {
        case isActive = "is_active"
        case isActiveCamel = "isActive"
        case publicURLSnake = "public_url"
        case url
        case expiresAtEpochSnake = "expires_at_epoch"
        case remotePortSnake = "remote_port"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let legacy = try decoder.container(keyedBy: LegacyCodingKeys.self)
        let active: Bool
        if let v = try c.decodeIfPresent(Bool.self, forKey: .active) {
            active = v
        } else if let v = try legacy.decodeIfPresent(Bool.self, forKey: .isActive) {
            active = v
        } else if let v = try legacy.decodeIfPresent(Bool.self, forKey: .isActiveCamel) {
            active = v
        } else {
            active = try c.decode(Bool.self, forKey: .active)
        }
        let pid = try c.decodeIfPresent(Int.self, forKey: .pid)
        let publicURL = try c.decodeIfPresent(String.self, forKey: .publicURL)
            ?? (try legacy.decodeIfPresent(String.self, forKey: .publicURLSnake))
            ?? (try legacy.decodeIfPresent(String.self, forKey: .url))
        let expiresAtEpoch = try c.decodeIfPresent(TimeInterval.self, forKey: .expiresAtEpoch)
            ?? (try legacy.decodeIfPresent(TimeInterval.self, forKey: .expiresAtEpochSnake))
        let remotePort = try c.decodeIfPresent(Int.self, forKey: .remotePort)
            ?? (try legacy.decodeIfPresent(Int.self, forKey: .remotePortSnake))
        self.init(active: active, pid: pid, publicURL: publicURL, expiresAtEpoch: expiresAtEpoch, remotePort: remotePort)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(active, forKey: .active)
        try c.encodeIfPresent(pid, forKey: .pid)
        try c.encodeIfPresent(publicURL, forKey: .publicURL)
        try c.encodeIfPresent(expiresAtEpoch, forKey: .expiresAtEpoch)
        try c.encodeIfPresent(remotePort, forKey: .remotePort)
    }

    public static func parse(fromJSONObject obj: [String: Any]) -> RemoteCloudflareSnapshot? {
        guard let active = shuttleOptionalBool(obj, "active", "is_active", "isActive") else { return nil }
        // Intentionally ignore legacy `"is_named"` / `"isNamed"` keys from older remote state files.
        return RemoteCloudflareSnapshot(
            active: active,
            pid: shuttleOptionalInt(obj, "pid"),
            publicURL: shuttleString(obj, "public_url", "publicURL", "url"),
            expiresAtEpoch: shuttleDouble(obj, "expires_at_epoch", "expiresAtEpoch"),
            remotePort: shuttleOptionalInt(obj, "remote_port", "remotePort")
        )
    }
}

/// Authoritative remote swap daemon (`swapd.py`) liveness snapshot.
public struct RemoteSwapdSnapshot: Sendable, Equatable, Hashable, Codable {
    public let pid: Int?
    public let isAlive: Bool

    public init(pid: Int? = nil, isAlive: Bool = false) {
        self.pid = pid.flatMap { $0 > 0 ? $0 : nil }
        self.isAlive = isAlive
    }

    public static func parse(fromJSONObject obj: [String: Any]) -> RemoteSwapdSnapshot? {
        guard let isAlive = shuttleOptionalBool(obj, "is_alive", "isAlive", "alive") else { return nil }
        return RemoteSwapdSnapshot(
            pid: shuttleOptionalInt(obj, "pid"),
            isAlive: isAlive
        )
    }
}

/// Authoritative remote inference auth state inspected on the Colab VM.
public struct RemoteAuthSnapshot: Sendable, Equatable, Hashable, Codable {
    public let requiresAPIKey: Bool
    public let bearerToken: String?

    public init(requiresAPIKey: Bool = false, bearerToken: String? = nil) {
        self.requiresAPIKey = requiresAPIKey
        self.bearerToken = shuttleTrimmed(bearerToken)
    }

    public static func parse(fromJSONObject obj: [String: Any]) -> RemoteAuthSnapshot? {
        guard let requiresAPIKey = shuttleOptionalBool(obj, "requires_api_key", "requiresAPIKey") else { return nil }
        return RemoteAuthSnapshot(
            requiresAPIKey: requiresAPIKey,
            bearerToken: shuttleString(obj, "bearer_token", "bearerToken")
        )
    }
}

/// Aggregated remote VM truth snapshot returned by atomic inspect/claim/park shuttle probes.
public struct RemoteShuttleTruthSnapshot: Sendable, Equatable, Hashable, Codable {
    public let owner: RemoteOwnerLease?
    public let workload: RemoteWorkloadSnapshot?
    public let watchdog: RemoteWatchdogSnapshot?
    public let drive: RemoteDriveSnapshot?
    public let cloudflare: RemoteCloudflareSnapshot?
    public let swapd: RemoteSwapdSnapshot?
    public let auth: RemoteAuthSnapshot?
    public let vmBootAtEpoch: TimeInterval?
    public let billingStartedAtEpoch: TimeInterval?
    public let claimed: Bool
    public let fencedOut: Bool

    public init(
        owner: RemoteOwnerLease? = nil,
        workload: RemoteWorkloadSnapshot? = nil,
        watchdog: RemoteWatchdogSnapshot? = nil,
        drive: RemoteDriveSnapshot? = nil,
        cloudflare: RemoteCloudflareSnapshot? = nil,
        swapd: RemoteSwapdSnapshot? = nil,
        auth: RemoteAuthSnapshot? = nil,
        vmBootAtEpoch: TimeInterval? = nil,
        billingStartedAtEpoch: TimeInterval? = nil,
        claimed: Bool = false,
        fencedOut: Bool = false
    ) {
        self.owner = owner
        self.workload = workload
        self.watchdog = watchdog
        self.drive = drive
        self.cloudflare = cloudflare
        self.swapd = swapd
        self.auth = auth
        self.vmBootAtEpoch = vmBootAtEpoch.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        self.billingStartedAtEpoch = billingStartedAtEpoch.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        self.claimed = claimed
        self.fencedOut = fencedOut
    }

    private enum CodingKeys: String, CodingKey {
        case owner, workload, watchdog, drive, cloudflare, swapd, auth
        case vmBootAtEpoch, billingStartedAtEpoch, claimed, fencedOut
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            owner: try c.decodeIfPresent(RemoteOwnerLease.self, forKey: .owner),
            workload: try c.decodeIfPresent(RemoteWorkloadSnapshot.self, forKey: .workload),
            watchdog: try c.decodeIfPresent(RemoteWatchdogSnapshot.self, forKey: .watchdog),
            drive: try c.decodeIfPresent(RemoteDriveSnapshot.self, forKey: .drive),
            cloudflare: try c.decodeIfPresent(RemoteCloudflareSnapshot.self, forKey: .cloudflare),
            swapd: try c.decodeIfPresent(RemoteSwapdSnapshot.self, forKey: .swapd),
            auth: try c.decodeIfPresent(RemoteAuthSnapshot.self, forKey: .auth),
            vmBootAtEpoch: try c.decodeIfPresent(TimeInterval.self, forKey: .vmBootAtEpoch),
            billingStartedAtEpoch: try c.decodeIfPresent(TimeInterval.self, forKey: .billingStartedAtEpoch),
            claimed: try c.decodeIfPresent(Bool.self, forKey: .claimed) ?? false,
            fencedOut: try c.decodeIfPresent(Bool.self, forKey: .fencedOut) ?? false
        )
    }

    /// Parses a remote shuttle probe JSON object (accepts both snake_case from Python bridge and camelCase).
    public static func parse(fromJSONObject obj: [String: Any]) -> RemoteShuttleTruthSnapshot {
        let owner = (obj["owner"] as? [String: Any]).flatMap(RemoteOwnerLease.parse(fromJSONObject:))
        let workload = (obj["workload"] as? [String: Any]).flatMap(RemoteWorkloadSnapshot.parse(fromJSONObject:))
        let watchdog = (obj["watchdog"] as? [String: Any]).flatMap(RemoteWatchdogSnapshot.parse(fromJSONObject:))
        let drive = (obj["drive"] as? [String: Any]).flatMap(RemoteDriveSnapshot.parse(fromJSONObject:))
        let cloudflare = (obj["cloudflare"] as? [String: Any]).flatMap(RemoteCloudflareSnapshot.parse(fromJSONObject:))
        let swapd = (obj["swapd"] as? [String: Any]).flatMap(RemoteSwapdSnapshot.parse(fromJSONObject:))
        let auth = (obj["auth"] as? [String: Any]).flatMap(RemoteAuthSnapshot.parse(fromJSONObject:))
        let vmBoot = shuttleDouble(obj, "vm_boot_at_epoch", "vmBootAtEpoch") ?? workload?.vmBootAtEpoch
        let billingStart = shuttleDouble(obj, "billing_started_at_epoch", "billingStartedAtEpoch") ?? workload?.billingStartedAtEpoch
        let claimed = shuttleOptionalBool(obj, "claimed") ?? false
        let fencedOut = shuttleOptionalBool(obj, "fenced_out", "fencedOut") ?? false
        return RemoteShuttleTruthSnapshot(
            owner: owner,
            workload: workload,
            watchdog: watchdog,
            drive: drive,
            cloudflare: cloudflare,
            swapd: swapd,
            auth: auth,
            vmBootAtEpoch: vmBoot,
            billingStartedAtEpoch: billingStart,
            claimed: claimed,
            fencedOut: fencedOut
        )
    }

    public static func parse(fromJSONData data: Data) -> RemoteShuttleTruthSnapshot? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return parse(fromJSONObject: obj)
    }
}

// MARK: - GCP Runtime Region Resolution

/// Country or territory hosting a Google Cloud Compute Engine region.
public enum ColabRegionCountry: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case australia, belgium, brazil, canada, chile, finland, france, germany
    case hongKong, india, indonesia, israel, italy, japan, mexico, netherlands
    case poland, qatar, saudiArabia, singapore, southAfrica, southKorea, spain
    case sweden, switzerland, taiwan, thailand, unitedKingdom, unitedStates

    public var englishName: String {
        switch self {
        case .australia: "Australia"
        case .belgium: "Belgium"
        case .brazil: "Brazil"
        case .canada: "Canada"
        case .chile: "Chile"
        case .finland: "Finland"
        case .france: "France"
        case .germany: "Germany"
        case .hongKong: "Hong Kong"
        case .india: "India"
        case .indonesia: "Indonesia"
        case .israel: "Israel"
        case .italy: "Italy"
        case .japan: "Japan"
        case .mexico: "Mexico"
        case .netherlands: "Netherlands"
        case .poland: "Poland"
        case .qatar: "Qatar"
        case .saudiArabia: "Saudi Arabia"
        case .singapore: "Singapore"
        case .southAfrica: "South Africa"
        case .southKorea: "South Korea"
        case .spain: "Spain"
        case .sweden: "Sweden"
        case .switzerland: "Switzerland"
        case .taiwan: "Taiwan"
        case .thailand: "Thailand"
        case .unitedKingdom: "United Kingdom"
        case .unitedStates: "United States"
        }
    }

    public var chineseName: String {
        switch self {
        case .australia: "澳大利亚"
        case .belgium: "比利时"
        case .brazil: "巴西"
        case .canada: "加拿大"
        case .chile: "智利"
        case .finland: "芬兰"
        case .france: "法国"
        case .germany: "德国"
        case .hongKong: "香港"
        case .india: "印度"
        case .indonesia: "印度尼西亚"
        case .israel: "以色列"
        case .italy: "意大利"
        case .japan: "日本"
        case .mexico: "墨西哥"
        case .netherlands: "荷兰"
        case .poland: "波兰"
        case .qatar: "卡塔尔"
        case .saudiArabia: "沙特阿拉伯"
        case .singapore: "新加坡"
        case .southAfrica: "南非"
        case .southKorea: "韩国"
        case .spain: "西班牙"
        case .sweden: "瑞典"
        case .switzerland: "瑞士"
        case .taiwan: "台湾"
        case .thailand: "泰国"
        case .unitedKingdom: "英国"
        case .unitedStates: "美国"
        }
    }

    public var isoCode: String {
        switch self {
        case .australia: "AU"
        case .belgium: "BE"
        case .brazil: "BR"
        case .canada: "CA"
        case .chile: "CL"
        case .finland: "FI"
        case .france: "FR"
        case .germany: "DE"
        case .hongKong: "HK"
        case .india: "IN"
        case .indonesia: "ID"
        case .israel: "IL"
        case .italy: "IT"
        case .japan: "JP"
        case .mexico: "MX"
        case .netherlands: "NL"
        case .poland: "PL"
        case .qatar: "QA"
        case .saudiArabia: "SA"
        case .singapore: "SG"
        case .southAfrica: "ZA"
        case .southKorea: "KR"
        case .spain: "ES"
        case .sweden: "SE"
        case .switzerland: "CH"
        case .taiwan: "TW"
        case .thailand: "TH"
        case .unitedKingdom: "GB"
        case .unitedStates: "US"
        }
    }
}

/// Google Cloud region inferred from a Colab runtime's `runtime_proxy_url` host
/// (e.g. `https://8080-m-s-usw1b11-...-b.us-west1.prod.r.colab.dev` -> `us-west1` / United States).
public struct ColabRuntimeRegion: Sendable, Equatable, Hashable, Codable {
    public let code: String
    public let country: ColabRegionCountry?

    public init(code: String, country: ColabRegionCountry?) {
        self.code = code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.country = country
    }

    public init(code: String) {
        let normalized = code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.code = normalized
        self.country = Self.country(forRegionCode: normalized)
    }

    public var countryEnglishName: String? { country?.englishName }
    public var countryChineseName: String? { country?.chineseName }
    public var isoCountryCode: String? { country?.isoCode }

    /// Concise display label combining country/territory and region code (falls back to raw code for unknown regions).
    public var displayLabel: String {
        displayLabel(preferChinese: false)
    }

    public func displayLabel(preferChinese: Bool) -> String {
        guard let country else { return code }
        let name = preferChinese ? country.chineseName : country.englishName
        return "\(name) (\(code))"
    }

    /// Parses a GCP region from a Colab `runtime_proxy_url` or bare proxy host.
    /// Returns `nil` when no host label matches `<lowercase-area>-<lowercase-direction><digits>` (zones like `us-west1-b` are rejected).
    public static func parse(runtimeProxyURL: String?) -> ColabRuntimeRegion? {
        guard let trimmed = shuttleTrimmed(runtimeProxyURL) else { return nil }
        let host: String?
        if trimmed.contains("://") {
            host = URL(string: trimmed)?.host
        } else {
            host = URL(string: "https://\(trimmed)")?.host
        }
        guard let normalizedHost = host?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !normalizedHost.isEmpty
        else {
            return nil
        }
        for labelSub in normalizedHost.split(separator: ".") {
            let label = String(labelSub)
            if isRegionLabel(label) {
                return ColabRuntimeRegion(code: label, country: country(forRegionCode: label))
            }
        }
        return nil
    }

    /// Matches `<ascii-lowercase-area>-<ascii-lowercase-direction><ascii-digits>` (e.g. `us-west1`, `europe-west10`, `northamerica-northeast2`).
    public static func isRegionLabel(_ label: String) -> Bool {
        guard let dashIndex = label.firstIndex(of: "-") else { return false }
        let area = label[..<dashIndex]
        let rest = label[label.index(after: dashIndex)...]
        guard !area.isEmpty, area.utf8.allSatisfy({ $0 >= 97 && $0 <= 122 }) else { return false }
        guard let firstDigit = rest.firstIndex(where: { !($0.isASCII && $0 >= "a" && $0 <= "z") }) else {
            return false
        }
        let direction = rest[..<firstDigit]
        let number = rest[firstDigit...]
        guard !direction.isEmpty, !number.isEmpty else { return false }
        return number.utf8.allSatisfy { $0 >= 48 && $0 <= 57 }
    }

    /// Maps the 43 Google Compute Engine regions to their hosting country or territory.
    public static func country(forRegionCode region: String) -> ColabRegionCountry? {
        switch region.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "africa-south1": .southAfrica
        case "asia-east1": .taiwan
        case "asia-east2": .hongKong
        case "asia-northeast1", "asia-northeast2": .japan
        case "asia-northeast3": .southKorea
        case "asia-south1", "asia-south2": .india
        case "asia-southeast1": .singapore
        case "asia-southeast2": .indonesia
        case "asia-southeast3": .thailand
        case "australia-southeast1", "australia-southeast2": .australia
        case "europe-central2": .poland
        case "europe-north1": .finland
        case "europe-north2": .sweden
        case "europe-southwest1": .spain
        case "europe-west1": .belgium
        case "europe-west2": .unitedKingdom
        case "europe-west3", "europe-west10": .germany
        case "europe-west4": .netherlands
        case "europe-west6": .switzerland
        case "europe-west8", "europe-west12": .italy
        case "europe-west9": .france
        case "me-central1": .qatar
        case "me-central2": .saudiArabia
        case "me-west1": .israel
        case "northamerica-northeast1", "northamerica-northeast2": .canada
        case "northamerica-south1": .mexico
        case "southamerica-east1": .brazil
        case "southamerica-west1": .chile
        case "us-central1", "us-east1", "us-east4", "us-east5", "us-south1",
             "us-west1", "us-west2", "us-west3", "us-west4": .unitedStates
        default: nil
        }
    }
}

// MARK: - llama-server Extra Arguments Sanitizer

public enum ColabLlamaArgsValidationError: Sendable, Equatable, Hashable, Codable, Error {
    case forbiddenMetacharacter(String)
    case forbiddenControlCharacter
    case unclosedQuote
    case danglingEscape
    case reservedFlag(String)
}

/// Pure Swift security validator and quote-aware argv tokenizer for user-supplied `llama-server` extra arguments.
/// Rejects shell-injection metacharacters (`;`, `|`, `&`, `` ` ``, `$()`, `${}`, `\n`, `\r`, control bytes)
/// and managed/one-shot CLI flags fail-closed across the input while permitting standard `--flag value` and quoted strings.
public enum ColabLlamaArgsSanitizer {
    private static let forbiddenSingleChars: [Character] = [";", "|", "&", "`"]

    /// Managed runtime flags and one-shot exit flags that user `extraLlamaArgs` must never override.
    public static let reservedFlags: Set<String> = [
        "--host", "--port",
        "-m", "--model", "--model-url", "-mu",
        "-hf", "--hf-repo", "-hff", "--hf-file",
        "--mmproj", "-mmu", "--mmproj-url", "--no-mmproj",
        "-a", "--alias",
        "--api-key", "--api-key-file",
        "--ssl-key-file", "--ssl-cert-file",
        "-h", "--help", "--usage", "--version", "--list-devices"
    ]

    public static func validate(_ raw: String) -> ColabLlamaArgsValidationError? {
        switch sanitize(raw) {
        case .success: nil
        case .failure(let error): error
        }
    }

    public static func tokenize(_ raw: String) throws(ColabLlamaArgsValidationError) -> [String] {
        switch sanitize(raw) {
        case .success(let tokens): return tokens
        case .failure(let error): throw error
        }
    }

    public static func sanitize(_ raw: String) -> Result<[String], ColabLlamaArgsValidationError> {
        // 1. Fail-closed pre-scan for control chars and shell-injection metacharacters anywhere in input.
        for scalar in raw.unicodeScalars {
            if scalar == "\n" || scalar == "\r" || scalar.value == 0 || (scalar.value < 0x20 && scalar != "\t") {
                return .failure(.forbiddenControlCharacter)
            }
        }
        for ch in raw {
            if forbiddenSingleChars.contains(ch) {
                return .failure(.forbiddenMetacharacter(String(ch)))
            }
        }
        if raw.contains("$(") {
            return .failure(.forbiddenMetacharacter("$()"))
        }
        if raw.contains("${") {
            return .failure(.forbiddenMetacharacter("${}"))
        }

        // 2. Quote-aware argv tokenization (no shell variable or command expansion).
        var tokens: [String] = []
        var current = ""
        var inToken = false
        var inSingleQuote = false
        var inDoubleQuote = false
        var index = raw.startIndex

        while index < raw.endIndex {
            let ch = raw[index]
            let nextIndex = raw.index(after: index)

            if inSingleQuote {
                if ch == "'" {
                    inSingleQuote = false
                } else {
                    current.append(ch)
                }
                index = nextIndex
                continue
            }

            if inDoubleQuote {
                if ch == "\"" {
                    inDoubleQuote = false
                    index = nextIndex
                } else if ch == "\\" {
                    guard nextIndex < raw.endIndex else {
                        return .failure(.danglingEscape)
                    }
                    let escaped = raw[nextIndex]
                    if escaped == "\"" || escaped == "\\" {
                        current.append(escaped)
                    } else {
                        current.append("\\")
                        current.append(escaped)
                    }
                    index = raw.index(after: nextIndex)
                } else {
                    current.append(ch)
                    index = nextIndex
                }
                continue
            }

            // Unquoted mode
            if ch == " " || ch == "\t" {
                if inToken {
                    tokens.append(current)
                    current = ""
                    inToken = false
                }
                index = nextIndex
            } else if ch == "'" {
                inSingleQuote = true
                inToken = true
                index = nextIndex
            } else if ch == "\"" {
                inDoubleQuote = true
                inToken = true
                index = nextIndex
            } else if ch == "\\" {
                guard nextIndex < raw.endIndex else {
                    return .failure(.danglingEscape)
                }
                inToken = true
                current.append(raw[nextIndex])
                index = raw.index(after: nextIndex)
            } else {
                inToken = true
                current.append(ch)
                index = nextIndex
            }
        }

        if inSingleQuote || inDoubleQuote {
            return .failure(.unclosedQuote)
        }
        if inToken {
            tokens.append(current)
        }
        // 3. Reject managed / one-shot CLI flags (including `--flag=value` and mixed-case variants).
        for token in tokens {
            let flagName = token.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                .first
                .map { String($0).lowercased() } ?? token.lowercased()
            if reservedFlags.contains(flagName) {
                return .failure(.reservedFlag(flagName))
            }
        }
        return .success(tokens)
    }

    /// Extracts the last explicit context window override (`-c`, `--ctx-size`, `-c=N`, `--ctx-size=N`) from `raw`.
    /// Returns `nil` when absent/unparseable, `0` for `-c 0` (model native max), or a positive integer token count.
    public static func extractContextSizeOverride(from raw: String) -> Int? {
        guard case .success(let tokens) = sanitize(raw), !tokens.isEmpty else { return nil }
        var found: Int? = nil
        var idx = 0
        while idx < tokens.count {
            let tok = tokens[idx]
            let lower = tok.lowercased()
            if tok == "-c" || lower == "--ctx-size" {
                if idx + 1 < tokens.count, let parsed = Int(tokens[idx + 1]), parsed >= 0 {
                    found = parsed
                    idx += 2
                    continue
                }
            } else if lower.hasPrefix("--ctx-size=") {
                let rawVal = String(tok.dropFirst("--ctx-size=".count))
                if let parsed = Int(rawVal), parsed >= 0 {
                    found = parsed
                }
            } else if tok.hasPrefix("-c=") {
                let rawVal = String(tok.dropFirst("-c=".count))
                if let parsed = Int(rawVal), parsed >= 0 {
                    found = parsed
                }
            }
            idx += 1
        }
        return found
    }

    /// Strips explicit `-c` / `--ctx-size` flags from `raw` while preserving all other arguments verbatim.
    /// Returns `raw` untouched when no valid context size flag is present or `raw` fails tokenization.
    public static func removingContextSizeFlags(from raw: String) -> String {
        guard extractContextSizeOverride(from: raw) != nil,
              case .success(let tokens) = sanitize(raw) else { return raw }
        var kept: [String] = []
        var idx = 0
        while idx < tokens.count {
            let tok = tokens[idx]
            let lower = tok.lowercased()
            if tok == "-c" || lower == "--ctx-size" {
                if idx + 1 < tokens.count, let parsed = Int(tokens[idx + 1]), parsed >= 0 {
                    idx += 2
                    continue
                }
            } else if lower.hasPrefix("--ctx-size=") {
                let rawVal = String(tok.dropFirst("--ctx-size=".count))
                if let parsed = Int(rawVal), parsed >= 0 {
                    idx += 1
                    continue
                }
            } else if tok.hasPrefix("-c=") {
                let rawVal = String(tok.dropFirst("-c=".count))
                if let parsed = Int(rawVal), parsed >= 0 {
                    idx += 1
                    continue
                }
            }
            kept.append(tok)
            idx += 1
        }
        return kept.map { token in
            if token.isEmpty || token.contains(" ") || token.contains("\t") || token.contains("\"") || token.contains("'") || token.contains("\\") {
                let escaped = token.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
                return "\"\(escaped)\""
            }
            return token
        }.joined(separator: " ")
    }
}

// MARK: - Single-GPU Measured Burn Rate Calibration

/// Lightweight calibrated CU/hour burn rate derived strictly from single-card isolated balance samples.
public struct MeasuredBurnRateSnapshot: Sendable, Equatable, Hashable, Codable {
    public static let minimumSampleIntervalSeconds: TimeInterval = 180
    public static let maximumSampleIntervalSeconds: TimeInterval = 14_400
    public static let minimumBalanceDeltaCU: Double = 0.05
    public static let minRatioToStaticRate: Double = 0.25
    public static let maxRatioToStaticRate: Double = 3.0

    public let accelerator: ColabAccelerator
    public let measuredCUPerHour: Double
    public let sampleDurationSeconds: TimeInterval
    public let deltaCU: Double
    public let measuredAt: Date

    public init(
        accelerator: ColabAccelerator,
        measuredCUPerHour: Double,
        sampleDurationSeconds: TimeInterval,
        deltaCU: Double,
        measuredAt: Date
    ) {
        self.accelerator = accelerator
        self.measuredCUPerHour = measuredCUPerHour.isFinite ? max(0, measuredCUPerHour) : 0
        self.sampleDurationSeconds = sampleDurationSeconds.isFinite ? max(0, sampleDurationSeconds) : 0
        self.deltaCU = deltaCU.isFinite ? max(0, deltaCU) : 0
        self.measuredAt = measuredAt
    }

    /// Calibrates burn rate ONLY when a single GPU is running (`activeAssignments == 1` on both snapshots)
    /// and the sampling window, balance delta, and plausibility bounds relative to the static table all pass.
    public static func calibrate(
        accelerator: ColabAccelerator,
        baseline: ComputeUsageSnapshot,
        current: ComputeUsageSnapshot
    ) -> MeasuredBurnRateSnapshot? {
        guard baseline.activeAssignments == 1, current.activeAssignments == 1 else { return nil }
        let elapsed = current.fetchedAt.timeIntervalSince(baseline.fetchedAt)
        guard elapsed.isFinite,
              elapsed >= minimumSampleIntervalSeconds,
              elapsed <= maximumSampleIntervalSeconds
        else {
            return nil
        }
        guard baseline.balanceCU.isFinite, current.balanceCU.isFinite else { return nil }
        let deltaCU = baseline.balanceCU - current.balanceCU
        guard deltaCU.isFinite, deltaCU >= minimumBalanceDeltaCU else { return nil }

        let measuredRate = deltaCU / (elapsed / 3600.0)
        let staticRate = accelerator.estimatedCUPerHour
        guard measuredRate.isFinite,
              staticRate.isFinite,
              staticRate > 0,
              measuredRate >= staticRate * minRatioToStaticRate,
              measuredRate <= staticRate * maxRatioToStaticRate
        else {
            return nil
        }

        return MeasuredBurnRateSnapshot(
            accelerator: accelerator,
            measuredCUPerHour: measuredRate,
            sampleDurationSeconds: elapsed,
            deltaCU: deltaCU,
            measuredAt: current.fetchedAt
        )
    }

    /// Returns the calibrated rate if it matches `accelerator` and is finite & positive; otherwise falls back to the static rate.
    public static func effectiveRateCUPerHour(
        for accelerator: ColabAccelerator,
        measured: MeasuredBurnRateSnapshot?
    ) -> Double {
        guard let measured,
              measured.accelerator == accelerator,
              measured.measuredCUPerHour.isFinite,
              measured.measuredCUPerHour > 0
        else {
            return accelerator.estimatedCUPerHour
        }
        return measured.measuredCUPerHour
    }
}

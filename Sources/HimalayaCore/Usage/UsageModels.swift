public import Foundation

/// Bounds and overflow-safe saturating arithmetic helpers for raw and aggregated token counters.
///
/// Prevents corrupt/malformed telemetry values (e.g. `Int64.max` varints or JSONL integers) from
/// triggering `Int64` arithmetic overflow traps (`SIGTRAP`) during per-turn totals or aggregation.
public enum UsageTokenLimits {
    /// Safe physical ceiling per individual turn token field (`1_000_000_000_000` = 1T tokens).
    public static let maxTokensPerField: Int64 = 1_000_000_000_000

    /// Clamps a signed token field into `0...maxTokensPerField`.
    public static func clampField(_ value: Int64) -> Int64 {
        min(max(0, value), maxTokensPerField)
    }

    /// Clamps a raw unsigned protobuf varint token field into `0...maxTokensPerField`,
    /// mapping negative two's-complement bit patterns to `0`.
    public static func clampUnsignedVarint(_ raw: UInt64) -> Int64 {
        let signed = Int64(bitPattern: raw)
        guard signed >= 0 else { return 0 }
        return min(signed, maxTokensPerField)
    }

    /// Saturating `Int64` addition clamped to `[Int64.min, Int64.max]`.
    public static func saturatingAdd(_ lhs: Int64, _ rhs: Int64) -> Int64 {
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        if overflow {
            return (lhs >= 0 && rhs >= 0) ? Int64.max : Int64.min
        }
        return sum
    }
}

/// Unique cross-source deduplication key for a single Antigravity planner response turn.
/// Path A (SQLite WAL) and Path B (JSONL transcript) converge strictly on `(conversationID, stepIndex)`.
public struct TurnKey: Sendable, Equatable, Hashable, Codable, Comparable, Identifiable {
    public var id: TurnKey { self }
    public let conversationID: String
    public let stepIndex: Int

    public init(conversationID: String, stepIndex: Int) {
        self.conversationID = conversationID
        self.stepIndex = stepIndex
    }

    public static func < (lhs: TurnKey, rhs: TurnKey) -> Bool {
        if lhs.conversationID != rhs.conversationID {
            return lhs.conversationID < rhs.conversationID
        }
        return lhs.stepIndex < rhs.stepIndex
    }
}

/// Collection source of a raw usage turn.
public enum UsageTelemetrySource: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case sqliteProtobuf
    case transcriptJSONL
}

/// Price-free raw usage telemetry turn persisted in the incremental scan cache.
///
/// Pricing and cost calculations are strictly decoupled from raw telemetry so that
/// refreshing the pricing catalog immediately re-prices historical usage in memory
/// without re-scanning SQLite databases or JSONL transcripts.
///
/// Token semantics (Antigravity additive model):
/// - `inputTokens` represents fresh (non-cached) prompt tokens.
/// - `totalPromptTokens = inputTokens + cacheReadTokens + cacheWriteTokens + cacheWrite1hTokens`.
/// - `outputTokens` ALREADY includes `thinkingTokens` (`#3 == #9 + #10`); never sum both for billing.
public struct RawUsageTurn: Sendable, Equatable, Hashable, Codable {
    public let conversationID: String
    public let stepIndex: Int
    public let timestamp: Date?
    public let rawModelID: String
    public let displayLabel: String?
    public let inputTokens: Int64
    public let outputTokens: Int64
    public let thinkingTokens: Int64?
    public let cacheReadTokens: Int64
    public let cacheWriteTokens: Int64
    public let cacheWrite1hTokens: Int64
    public let ttftMs: Int64?
    public let streamingMs: Int64?
    public let hasNativeTiming: Bool
    public let hasExplicitCacheFields: Bool
    public let source: UsageTelemetrySource
    public let responseID: String?

    public init(
        conversationID: String,
        stepIndex: Int,
        timestamp: Date?,
        rawModelID: String,
        displayLabel: String? = nil,
        inputTokens: Int64,
        outputTokens: Int64,
        thinkingTokens: Int64? = nil,
        cacheReadTokens: Int64 = 0,
        cacheWriteTokens: Int64 = 0,
        cacheWrite1hTokens: Int64 = 0,
        ttftMs: Int64? = nil,
        streamingMs: Int64? = nil,
        hasNativeTiming: Bool = false,
        hasExplicitCacheFields: Bool = false,
        source: UsageTelemetrySource = .sqliteProtobuf,
        responseID: String? = nil
    ) {
        self.conversationID = conversationID
        self.stepIndex = stepIndex
        self.timestamp = timestamp
        self.rawModelID = rawModelID
        self.displayLabel = displayLabel
        self.inputTokens = UsageTokenLimits.clampField(inputTokens)
        self.outputTokens = UsageTokenLimits.clampField(outputTokens)
        self.thinkingTokens = thinkingTokens.map { UsageTokenLimits.clampField($0) }
        self.cacheReadTokens = UsageTokenLimits.clampField(cacheReadTokens)
        self.cacheWriteTokens = UsageTokenLimits.clampField(cacheWriteTokens)
        self.cacheWrite1hTokens = UsageTokenLimits.clampField(cacheWrite1hTokens)
        self.ttftMs = ttftMs
        self.streamingMs = streamingMs
        self.hasNativeTiming = hasNativeTiming
        self.hasExplicitCacheFields = hasExplicitCacheFields
        self.source = source
        self.responseID = responseID
    }

    public var turnKey: TurnKey {
        TurnKey(conversationID: conversationID, stepIndex: stepIndex)
    }

    public var totalPromptTokens: Int64 {
        let a = UsageTokenLimits.saturatingAdd(UsageTokenLimits.clampField(inputTokens), UsageTokenLimits.clampField(cacheReadTokens))
        let b = UsageTokenLimits.saturatingAdd(UsageTokenLimits.clampField(cacheWriteTokens), UsageTokenLimits.clampField(cacheWrite1hTokens))
        return UsageTokenLimits.saturatingAdd(a, b)
    }

    public var totalTokens: Int64 {
        UsageTokenLimits.saturatingAdd(totalPromptTokens, UsageTokenLimits.clampField(outputTokens))
    }

    public var isEmptyUsage: Bool {
        inputTokens <= 0
            && outputTokens <= 0
            && cacheReadTokens <= 0
            && cacheWriteTokens <= 0
            && cacheWrite1hTokens <= 0
    }
}

/// Time window filter for usage aggregation.
public enum UsageTimeRange: String, Sendable, Equatable, Hashable, Codable, CaseIterable, Identifiable {
    case day24h
    case days7
    case days30
    case all

    public var id: String { rawValue }

    /// Rolling lower bound cutoff relative to `now`, or `nil` for `.all`.
    public func cutoffDate(relativeTo now: Date) -> Date? {
        switch self {
        case .day24h:
            return now.addingTimeInterval(-86_400)
        case .days7:
            return now.addingTimeInterval(-7 * 86_400)
        case .days30:
            return now.addingTimeInterval(-30 * 86_400)
        case .all:
            return nil
        }
    }
}

/// CC Switch-aligned calendar/rolling range presets for the Usage dashboard.
public enum UsageRangePreset: String, Sendable, Equatable, Hashable, Codable, CaseIterable, Identifiable {
    case today
    case last24h
    case days7
    case days14
    case days30
    case all

    public var id: String { rawValue }

    /// True when the trend chart renders hourly buckets (`当天` / `24H`).
    public var isHourlyChart: Bool {
        self == .today || self == .last24h
    }

    /// Corresponding rolling `UsageTimeRange` for backward-compatible bindings.
    public var equivalentTimeRange: UsageTimeRange {
        switch self {
        case .today, .last24h:
            return .day24h
        case .days7:
            return .days7
        case .days14, .days30:
            return .days30
        case .all:
            return .all
        }
    }

    /// Non-nil when this preset maps directly to one of the 4 precomputed `UsageTimeRange` buckets.
    public var directTimeRange: UsageTimeRange? {
        switch self {
        case .last24h: return .day24h
        case .days7: return .days7
        case .days30: return .days30
        case .all: return .all
        case .today, .days14: return nil
        }
    }

    public static func from(_ timeRange: UsageTimeRange) -> UsageRangePreset {
        switch timeRange {
        case .day24h: return .last24h
        case .days7: return .days7
        case .days30: return .days30
        case .all: return .all
        }
    }

    /// Exact lower bound cutoff matching CC Switch `usageRange.ts`:
    /// - `.today`: local start-of-day (`00:00:00`)
    /// - `.last24h`: rolling `now - 24h`
    /// - `.days7` / `.days14` / `.days30`: local calendar midnight `(N - 1)` days ago
    /// - `.all`: `nil` (unbounded)
    public func cutoffDate(relativeTo now: Date, calendar: Calendar = .current) -> Date? {
        switch self {
        case .today:
            return calendar.startOfDay(for: now)
        case .last24h:
            return now.addingTimeInterval(-86_400)
        case .days7:
            let todayStart = calendar.startOfDay(for: now)
            return calendar.date(byAdding: .day, value: -6, to: todayStart) ?? now.addingTimeInterval(-7 * 86_400)
        case .days14:
            let todayStart = calendar.startOfDay(for: now)
            return calendar.date(byAdding: .day, value: -13, to: todayStart) ?? now.addingTimeInterval(-14 * 86_400)
        case .days30:
            let todayStart = calendar.startOfDay(for: now)
            return calendar.date(byAdding: .day, value: -29, to: todayStart) ?? now.addingTimeInterval(-30 * 86_400)
        case .all:
            return nil
        }
    }
}

/// Interactive KPI metric selected in the Overview Hero strip and plotted in the Trend Chart.
public enum UsageOverviewMetric: String, Sendable, Equatable, Hashable, Codable, CaseIterable, Identifiable {
    case cost
    case requests
    case tokens
    case hitRate

    public var id: String { rawValue }
}

/// Chart visual style in the Usage Overview panel.
public enum UsageTrendChartStyle: String, Sendable, Equatable, Hashable, Codable, CaseIterable, Identifiable {
    case bar
    case area

    public var id: String { rawValue }
}

/// Columns available in the CC Switch-style Request Log table.
public enum UsageRequestColumnID: String, Sendable, Equatable, Hashable, Codable, CaseIterable, Identifiable {
    case time
    case model
    case cost
    case freshInput
    case output
    case cacheRead
    case cacheWrite
    case hitRate
    case speed
    case firstToken
    case duration

    public var id: String { rawValue }

    /// Locked columns cannot be hidden (time and model are primary row anchors).
    public var isLocked: Bool {
        self == .time || self == .model
    }

    public var isToggleable: Bool {
        !isLocked
    }

    public var isDefaultVisible: Bool {
        switch self {
        case .cacheWrite:
            return false
        default:
            return true
        }
    }

    public static var defaultVisibleSet: Set<UsageRequestColumnID> {
        Set(allCases.filter(\.isDefaultVisible))
    }

    public static var toggleableColumns: [UsageRequestColumnID] {
        allCases.filter { !$0.isLocked }
    }
}

/// Remote pricing data feeds supported by the dynamic pricing engine.
public enum RemotePricingSource: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case modelsDev
    case liteLLM
}

/// Origin tier of an applied model rate.
public enum PricingSourceTier: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case modelsDev
    case liteLLM
    case bundled
    case rateSchedule
}

/// Audit provenance describing how a turn or model summary was priced.
public enum CostProvenance: Sendable, Equatable, Hashable, Codable {
    case priced(PricingSourceTier)
    case unpriced

    public var isPriced: Bool {
        if case .priced = self { return true }
        return false
    }

    public var sourceTier: PricingSourceTier? {
        if case .priced(let tier) = self { return tier }
        return nil
    }
}

/// Token pricing rates in exact `Decimal` USD per 1,000,000 tokens.
public struct ModelPricingTierRates: Sendable, Equatable, Hashable, Codable {
    public let inputPerMillion: Decimal
    public let outputPerMillion: Decimal
    public let cacheReadPerMillion: Decimal?
    public let cacheWrite5mPerMillion: Decimal?
    public let cacheWrite1hPerMillion: Decimal?

    private enum CodingKeys: String, CodingKey {
        case inputPerMillion = "in"
        case outputPerMillion = "out"
        case cacheReadPerMillion = "cr"
        case cacheWrite5mPerMillion = "cw5"
        case cacheWrite1hPerMillion = "cw1h"
    }

    public init(
        inputPerMillion: Decimal,
        outputPerMillion: Decimal,
        cacheReadPerMillion: Decimal? = nil,
        cacheWrite5mPerMillion: Decimal? = nil,
        cacheWrite1hPerMillion: Decimal? = nil
    ) {
        self.inputPerMillion = inputPerMillion
        self.outputPerMillion = outputPerMillion
        self.cacheReadPerMillion = cacheReadPerMillion
        self.cacheWrite5mPerMillion = cacheWrite5mPerMillion
        self.cacheWrite1hPerMillion = cacheWrite1hPerMillion
    }

    /// True iff all present rates are finite (`!isNaN`) and non-negative (`>= 0`).
    public var isValid: Bool {
        guard !inputPerMillion.isNaN, inputPerMillion >= 0,
              !outputPerMillion.isNaN, outputPerMillion >= 0 else {
            return false
        }
        if let cr = cacheReadPerMillion, cr.isNaN || cr < 0 { return false }
        if let cw5 = cacheWrite5mPerMillion, cw5.isNaN || cw5 < 0 { return false }
        if let cw1h = cacheWrite1hPerMillion, cw1h.isNaN || cw1h < 0 { return false }
        return true
    }

    /// True iff all specified rates are zero (used to reject $0 subscription/free entries).
    public var isZeroPriced: Bool {
        inputPerMillion == 0
            && outputPerMillion == 0
            && (cacheReadPerMillion ?? 0) == 0
            && (cacheWrite5mPerMillion ?? 0) == 0
            && (cacheWrite1hPerMillion ?? 0) == 0
    }
}

/// Effective-date rate window for models with scheduled or historical price changes.
public struct EffectiveDateRateSchedule: Sendable, Equatable, Hashable, Codable {
    /// Inclusive lower bound (`nil` = unbounded past).
    public let effectiveFrom: Date?
    /// Exclusive upper bound (`nil` = unbounded future).
    public let effectiveUntil: Date?
    public let baseRates: ModelPricingTierRates
    public let contextThresholdTokens: Int64?
    public let aboveThreshold: ModelPricingTierRates?

    public init(
        effectiveFrom: Date? = nil,
        effectiveUntil: Date? = nil,
        baseRates: ModelPricingTierRates,
        contextThresholdTokens: Int64? = nil,
        aboveThreshold: ModelPricingTierRates? = nil
    ) {
        self.effectiveFrom = effectiveFrom
        self.effectiveUntil = effectiveUntil
        self.baseRates = baseRates
        self.contextThresholdTokens = contextThresholdTokens
        self.aboveThreshold = aboveThreshold
    }

    public func matches(timestamp: Date) -> Bool {
        if let from = effectiveFrom, timestamp < from {
            return false
        }
        if let until = effectiveUntil, timestamp >= until {
            return false
        }
        return true
    }
}

/// Full pricing specification for a single provider-scoped model entry.
/// All monetary rates are stored as exact `Decimal` USD per 1,000,000 tokens.
public struct ModelPricingEntry: Sendable, Equatable, Hashable, Codable {
    public let providerID: String
    public let modelID: String
    public let displayName: String?
    public let baseRates: ModelPricingTierRates
    public let contextThresholdTokens: Int64?
    public let aboveThreshold: ModelPricingTierRates?
    public let contextWindowTokens: Int64?
    public let effectiveDateSchedules: [EffectiveDateRateSchedule]
    public let sourceTier: PricingSourceTier

    private enum CodingKeys: String, CodingKey {
        case providerID = "p"
        case modelID = "m"
        case displayName = "n"
        case baseRates = "r"
        case contextThresholdTokens = "th"
        case aboveThreshold = "ab"
        case contextWindowTokens = "ctx"
        case effectiveDateSchedules = "sc"
        case sourceTier = "s"
    }

    public init(
        providerID: String,
        modelID: String,
        displayName: String? = nil,
        baseRates: ModelPricingTierRates,
        contextThresholdTokens: Int64? = nil,
        aboveThreshold: ModelPricingTierRates? = nil,
        contextWindowTokens: Int64? = nil,
        effectiveDateSchedules: [EffectiveDateRateSchedule] = [],
        sourceTier: PricingSourceTier
    ) {
        self.providerID = providerID
        self.modelID = modelID
        self.displayName = displayName
        self.baseRates = baseRates
        self.contextThresholdTokens = contextThresholdTokens
        self.aboveThreshold = aboveThreshold
        self.contextWindowTokens = contextWindowTokens
        self.effectiveDateSchedules = effectiveDateSchedules
        self.sourceTier = sourceTier
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.providerID = try container.decode(String.self, forKey: .providerID)
        self.modelID = try container.decode(String.self, forKey: .modelID)
        self.displayName = try container.decodeIfPresent(String.self, forKey: .displayName)
        self.baseRates = try container.decode(ModelPricingTierRates.self, forKey: .baseRates)
        self.contextThresholdTokens = try container.decodeIfPresent(Int64.self, forKey: .contextThresholdTokens)
        self.aboveThreshold = try container.decodeIfPresent(ModelPricingTierRates.self, forKey: .aboveThreshold)
        self.contextWindowTokens = try container.decodeIfPresent(Int64.self, forKey: .contextWindowTokens)
        self.effectiveDateSchedules = try container.decodeIfPresent([EffectiveDateRateSchedule].self, forKey: .effectiveDateSchedules) ?? []
        self.sourceTier = try container.decode(PricingSourceTier.self, forKey: .sourceTier)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(providerID, forKey: .providerID)
        try container.encode(modelID, forKey: .modelID)
        try container.encodeIfPresent(displayName, forKey: .displayName)
        try container.encode(baseRates, forKey: .baseRates)
        try container.encodeIfPresent(contextThresholdTokens, forKey: .contextThresholdTokens)
        try container.encodeIfPresent(aboveThreshold, forKey: .aboveThreshold)
        try container.encodeIfPresent(contextWindowTokens, forKey: .contextWindowTokens)
        if !effectiveDateSchedules.isEmpty {
            try container.encode(effectiveDateSchedules, forKey: .effectiveDateSchedules)
        }
        try container.encode(sourceTier, forKey: .sourceTier)
    }
}

/// Resolved effective pricing for a specific model and timestamp.
public struct ResolvedModelPricing: Sendable, Equatable, Hashable {
    public let canonicalFamilyID: String
    public let matchedProviderID: String
    public let matchedModelID: String
    public let displayName: String?
    public let baseRates: ModelPricingTierRates
    public let contextThresholdTokens: Int64?
    public let aboveThreshold: ModelPricingTierRates?
    public let provenance: CostProvenance

    public init(
        canonicalFamilyID: String,
        matchedProviderID: String,
        matchedModelID: String,
        displayName: String?,
        baseRates: ModelPricingTierRates,
        contextThresholdTokens: Int64?,
        aboveThreshold: ModelPricingTierRates?,
        provenance: CostProvenance
    ) {
        self.canonicalFamilyID = canonicalFamilyID
        self.matchedProviderID = matchedProviderID
        self.matchedModelID = matchedModelID
        self.displayName = displayName
        self.baseRates = baseRates
        self.contextThresholdTokens = contextThresholdTokens
        self.aboveThreshold = aboveThreshold
        self.provenance = provenance
    }
}

/// Per-turn exact USD cost breakdown.
public struct TurnCostBreakdown: Sendable, Equatable, Hashable, Codable {
    public let totalUSD: Decimal?
    public let inputUSD: Decimal?
    public let outputUSD: Decimal?
    public let cacheReadUSD: Decimal?
    public let cacheWrite5mUSD: Decimal?
    public let cacheWrite1hUSD: Decimal?
    public let usedAboveThresholdRates: Bool
    public let provenance: CostProvenance

    public init(
        totalUSD: Decimal?,
        inputUSD: Decimal?,
        outputUSD: Decimal?,
        cacheReadUSD: Decimal?,
        cacheWrite5mUSD: Decimal?,
        cacheWrite1hUSD: Decimal?,
        usedAboveThresholdRates: Bool,
        provenance: CostProvenance
    ) {
        self.totalUSD = totalUSD
        self.inputUSD = inputUSD
        self.outputUSD = outputUSD
        self.cacheReadUSD = cacheReadUSD
        self.cacheWrite5mUSD = cacheWrite5mUSD
        self.cacheWrite1hUSD = cacheWrite1hUSD
        self.usedAboveThresholdRates = usedAboveThresholdRates
        self.provenance = provenance
    }

    public static let unpriced = TurnCostBreakdown(
        totalUSD: nil,
        inputUSD: nil,
        outputUSD: nil,
        cacheReadUSD: nil,
        cacheWrite5mUSD: nil,
        cacheWrite1hUSD: nil,
        usedAboveThresholdRates: false,
        provenance: .unpriced
    )
}

/// Sort keys for `ModelUsageSummary` rows in the usage breakdown table.
public enum UsageModelSortKey: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case costDescending
    case tokensDescending
    case requestsDescending
    case decodeSpeedDescending
    case estimatedSpeedDescending
    case ttftAscending
    case cacheHitRateDescending
    case nameAscending
}

/// Active sub-view inside the Usage workspace.
public enum UsageViewTab: String, Sendable, Equatable, Hashable, Codable, CaseIterable, Identifiable {
    case models
    case requests

    public var id: String { rawValue }
}

/// Timing-availability filter for per-request telemetry inspection.
public enum UsageRequestTimingFilter: String, Sendable, Equatable, Hashable, Codable, CaseIterable, Identifiable {
    case all
    case timedOnly

    public var id: String { rawValue }
}

/// Sort keys for per-request telemetry rows.
public enum UsageRequestSortKey: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case timeDescending
    case decodeSpeedDescending
    case estimatedSpeedDescending
    case cacheHitRateDescending
    case tokensDescending
    case costDescending
    case ttftAscending
    case durationDescending
}

/// Explicit reason why a request's speed metric is `nil` (honest telemetry boundary).
public enum UsageSpeedExclusionReason: String, Sendable, Equatable, Hashable, Codable {
    case noNativeTiming
    case tooFewOutputTokens
    case tooShortStreamingDuration
    case implausibleBurstSpike
}

/// Compact immutable per-request telemetry record (zero pre-formatted display strings for low memory footprint).
public struct UsageRequestRecord: Sendable, Equatable, Hashable, Codable, Identifiable {
    public var id: TurnKey { turnKey }

    public let turnKey: TurnKey
    public let timestamp: Date?
    public let canonicalFamilyID: String
    public let displayName: String
    public let rawModelID: String
    /// Concrete tiered model ID displayed in the CC Switch-style request log (e.g. `gemini-4-carbon-medium`).
    public let displayModelID: String?
    public let inputTokens: Int64
    public let outputTokens: Int64
    public let thinkingTokens: Int64?
    public let cacheReadTokens: Int64
    public let cacheWrite5mTokens: Int64
    public let cacheWrite1hTokens: Int64
    public let totalPromptTokens: Int64
    public let totalTokens: Int64
    public let cacheHitRate: Double?
    public let ttftMs: Int64?
    public let streamingMs: Int64?
    public let totalDurationMs: Int64?
    public let decodeTokensPerSecond: Double?
    public let e2eTokensPerSecond: Double?
    /// CC Switch-aligned session estimated speed: `outputTokens / (totalDurationMs / 1000)`
    /// for requests with `outputTokens >= 200`, `totalDurationMs >= 1000ms`, and `<= 10,000 tok/s`.
    public let estimatedTokensPerSecond: Double?
    public let estimatedSpeedExclusionReason: UsageSpeedExclusionReason?
    public let speedExclusionReason: UsageSpeedExclusionReason?
    public let costBreakdown: TurnCostBreakdown
    public let source: UsageTelemetrySource
    public let responseID: String?

    public init(
        turnKey: TurnKey,
        timestamp: Date?,
        canonicalFamilyID: String,
        displayName: String,
        rawModelID: String,
        displayModelID: String? = nil,
        inputTokens: Int64,
        outputTokens: Int64,
        thinkingTokens: Int64?,
        cacheReadTokens: Int64,
        cacheWrite5mTokens: Int64,
        cacheWrite1hTokens: Int64,
        totalPromptTokens: Int64,
        totalTokens: Int64,
        cacheHitRate: Double?,
        ttftMs: Int64?,
        streamingMs: Int64?,
        totalDurationMs: Int64?,
        decodeTokensPerSecond: Double?,
        e2eTokensPerSecond: Double?,
        estimatedTokensPerSecond: Double? = nil,
        estimatedSpeedExclusionReason: UsageSpeedExclusionReason? = nil,
        speedExclusionReason: UsageSpeedExclusionReason?,
        costBreakdown: TurnCostBreakdown,
        source: UsageTelemetrySource,
        responseID: String?
    ) {
        self.turnKey = turnKey
        self.timestamp = timestamp
        self.canonicalFamilyID = canonicalFamilyID
        self.displayName = displayName
        self.rawModelID = rawModelID
        self.displayModelID = displayModelID
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.thinkingTokens = thinkingTokens
        self.cacheReadTokens = cacheReadTokens
        self.cacheWrite5mTokens = cacheWrite5mTokens
        self.cacheWrite1hTokens = cacheWrite1hTokens
        self.totalPromptTokens = totalPromptTokens
        self.totalTokens = totalTokens
        self.cacheHitRate = cacheHitRate
        self.ttftMs = ttftMs
        self.streamingMs = streamingMs
        self.totalDurationMs = totalDurationMs
        self.decodeTokensPerSecond = decodeTokensPerSecond
        self.e2eTokensPerSecond = e2eTokensPerSecond
        self.estimatedTokensPerSecond = estimatedTokensPerSecond
        self.estimatedSpeedExclusionReason = estimatedSpeedExclusionReason
        self.speedExclusionReason = speedExclusionReason
        self.costBreakdown = costBreakdown
        self.source = source
        self.responseID = responseID
    }

    public var effectiveDisplayModelID: String {
        displayModelID ?? rawModelID
    }

    public var cacheWriteTokens: Int64 {
        UsageTokenLimits.saturatingAdd(cacheWrite5mTokens, cacheWrite1hTokens)
    }

    public var totalCostUSD: Decimal? {
        costBreakdown.totalUSD
    }

    public var isPriced: Bool {
        costBreakdown.provenance.isPriced && costBreakdown.totalUSD != nil
    }
}

/// Aggregated per-model usage, speed, latency, and cost summary keyed by `canonicalFamilyID`.
public struct ModelUsageSummary: Sendable, Equatable, Hashable, Codable, Identifiable {
    public var id: String { canonicalFamilyID }

    public let canonicalFamilyID: String
    public let displayName: String
    public let providerID: String?
    public let requestCount: Int
    public let inputTokens: Int64
    public let outputTokens: Int64
    public let thinkingTokens: Int64
    public let cacheReadTokens: Int64
    public let cacheWrite5mTokens: Int64
    public let cacheWrite1hTokens: Int64
    public let cacheHitRate: Double?
    public let decodeTokensPerSecond: Double?
    public let e2eTokensPerSecond: Double?
    /// CC Switch-aligned weighted estimated speed: `Σ(eligible output) / (Σ(eligible totalDurationMs) / 1000)`.
    public let estimatedTokensPerSecond: Double?
    public let medianTTFTMs: Double?
    public let speedSampleCount: Int
    public let estimatedSpeedSampleCount: Int
    public let ttftSampleCount: Int
    public let totalCostUSD: Decimal?
    public let pricedRequestCount: Int
    public let unpricedRequestCount: Int
    public let costProvenance: CostProvenance
    /// Timestamp of the latest priced turn included in this model summary within the active window,
    /// enabling unit-rate disclosures to match the exact point-in-time schedule used for billing.
    public let latestPricedTimestamp: Date?

    public init(
        canonicalFamilyID: String,
        displayName: String,
        providerID: String?,
        requestCount: Int,
        inputTokens: Int64,
        outputTokens: Int64,
        thinkingTokens: Int64,
        cacheReadTokens: Int64,
        cacheWrite5mTokens: Int64,
        cacheWrite1hTokens: Int64,
        cacheHitRate: Double?,
        decodeTokensPerSecond: Double?,
        e2eTokensPerSecond: Double?,
        estimatedTokensPerSecond: Double? = nil,
        medianTTFTMs: Double?,
        speedSampleCount: Int,
        estimatedSpeedSampleCount: Int = 0,
        ttftSampleCount: Int,
        totalCostUSD: Decimal?,
        pricedRequestCount: Int,
        unpricedRequestCount: Int,
        costProvenance: CostProvenance,
        latestPricedTimestamp: Date? = nil
    ) {
        self.canonicalFamilyID = canonicalFamilyID
        self.displayName = displayName
        self.providerID = providerID
        self.requestCount = requestCount
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.thinkingTokens = thinkingTokens
        self.cacheReadTokens = cacheReadTokens
        self.cacheWrite5mTokens = cacheWrite5mTokens
        self.cacheWrite1hTokens = cacheWrite1hTokens
        self.cacheHitRate = cacheHitRate
        self.decodeTokensPerSecond = decodeTokensPerSecond
        self.e2eTokensPerSecond = e2eTokensPerSecond
        self.estimatedTokensPerSecond = estimatedTokensPerSecond
        self.medianTTFTMs = medianTTFTMs
        self.speedSampleCount = speedSampleCount
        self.estimatedSpeedSampleCount = estimatedSpeedSampleCount
        self.ttftSampleCount = ttftSampleCount
        self.totalCostUSD = totalCostUSD
        self.pricedRequestCount = pricedRequestCount
        self.unpricedRequestCount = unpricedRequestCount
        self.costProvenance = costProvenance
        self.latestPricedTimestamp = latestPricedTimestamp
    }

    public var cacheWriteTokens: Int64 {
        UsageTokenLimits.saturatingAdd(cacheWrite5mTokens, cacheWrite1hTokens)
    }

    public var totalPromptTokens: Int64 {
        let promptA = UsageTokenLimits.saturatingAdd(inputTokens, cacheReadTokens)
        return UsageTokenLimits.saturatingAdd(promptA, cacheWriteTokens)
    }

    public var totalTokens: Int64 {
        UsageTokenLimits.saturatingAdd(totalPromptTokens, outputTokens)
    }
}

/// Hourly aggregated bucket keyed by local `"YYYY-MM-DD HH:00"` for `当天` / `24H` trend charts.
public struct HourlyUsageBucket: Sendable, Equatable, Hashable, Codable, Identifiable {
    public var id: String { hourKey }

    public let hourKey: String
    public let hourStart: Date
    public let hourOfDay: Int
    public let requestCount: Int
    public let inputTokens: Int64
    public let outputTokens: Int64
    public let cacheReadTokens: Int64
    public let cacheWriteTokens: Int64
    public let totalTokens: Int64
    public let totalCostUSD: Decimal

    public init(
        hourKey: String,
        hourStart: Date,
        hourOfDay: Int,
        requestCount: Int,
        inputTokens: Int64,
        outputTokens: Int64,
        cacheReadTokens: Int64,
        cacheWriteTokens: Int64,
        totalTokens: Int64,
        totalCostUSD: Decimal
    ) {
        self.hourKey = hourKey
        self.hourStart = hourStart
        self.hourOfDay = hourOfDay
        self.requestCount = requestCount
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cacheReadTokens = cacheReadTokens
        self.cacheWriteTokens = cacheWriteTokens
        self.totalTokens = totalTokens
        self.totalCostUSD = totalCostUSD
    }

    public var cacheHitRate: Double? {
        let cacheable = UsageTokenLimits.saturatingAdd(
            UsageTokenLimits.saturatingAdd(inputTokens, cacheWriteTokens),
            cacheReadTokens
        )
        guard cacheable > 0 else { return nil }
        return Double(cacheReadTokens) / Double(cacheable)
    }
}

/// Daily aggregated bucket keyed by `"YYYY-MM-DD"`.
public struct DailyUsageBucket: Sendable, Equatable, Hashable, Codable, Identifiable {
    public var id: String { dayKey }

    public let dayKey: String
    public let dayStart: Date
    public let requestCount: Int
    public let inputTokens: Int64
    public let outputTokens: Int64
    public let cacheReadTokens: Int64
    public let cacheWriteTokens: Int64
    public let totalTokens: Int64
    public let totalCostUSD: Decimal
    public let pricedRequestCount: Int
    public let unpricedRequestCount: Int

    public init(
        dayKey: String,
        dayStart: Date,
        requestCount: Int,
        inputTokens: Int64,
        outputTokens: Int64,
        cacheReadTokens: Int64,
        cacheWriteTokens: Int64,
        totalTokens: Int64,
        totalCostUSD: Decimal,
        pricedRequestCount: Int,
        unpricedRequestCount: Int
    ) {
        self.dayKey = dayKey
        self.dayStart = dayStart
        self.requestCount = requestCount
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cacheReadTokens = cacheReadTokens
        self.cacheWriteTokens = cacheWriteTokens
        self.totalTokens = totalTokens
        self.totalCostUSD = totalCostUSD
        self.pricedRequestCount = pricedRequestCount
        self.unpricedRequestCount = unpricedRequestCount
    }

    public var cacheHitRate: Double? {
        let cacheable = UsageTokenLimits.saturatingAdd(
            UsageTokenLimits.saturatingAdd(inputTokens, cacheWriteTokens),
            cacheReadTokens
        )
        guard cacheable > 0 else { return nil }
        return Double(cacheReadTokens) / Double(cacheable)
    }
}

/// Complete immutable usage aggregation snapshot consumed by UI views and smoke harnesses.
public struct UsageAggregateSnapshot: Sendable, Equatable, Hashable, Codable {
    public let timeRange: UsageTimeRange
    public let generatedAt: Date
    public let totalRequests: Int
    public let pricedRequests: Int
    public let unpricedRequests: Int
    public let totalInputTokens: Int64
    public let totalOutputTokens: Int64
    public let totalThinkingTokens: Int64
    public let totalCacheReadTokens: Int64
    public let totalCacheWrite5mTokens: Int64
    public let totalCacheWrite1hTokens: Int64
    public let overallCacheHitRate: Double?
    public let weightedDecodeTokensPerSecond: Double?
    public let weightedE2ETokensPerSecond: Double?
    public let weightedEstimatedTokensPerSecond: Double?
    public let medianTTFTMs: Double?
    public let totalCostUSD: Decimal
    public let models: [ModelUsageSummary]
    public let dailyBuckets: [DailyUsageBucket]
    public let hourlyBuckets: [HourlyUsageBucket]
    public let requests: [UsageRequestRecord]

    public init(
        timeRange: UsageTimeRange,
        generatedAt: Date,
        totalRequests: Int,
        pricedRequests: Int,
        unpricedRequests: Int,
        totalInputTokens: Int64,
        totalOutputTokens: Int64,
        totalThinkingTokens: Int64,
        totalCacheReadTokens: Int64,
        totalCacheWrite5mTokens: Int64,
        totalCacheWrite1hTokens: Int64,
        overallCacheHitRate: Double?,
        weightedDecodeTokensPerSecond: Double?,
        weightedE2ETokensPerSecond: Double?,
        weightedEstimatedTokensPerSecond: Double? = nil,
        medianTTFTMs: Double?,
        totalCostUSD: Decimal,
        models: [ModelUsageSummary],
        dailyBuckets: [DailyUsageBucket],
        hourlyBuckets: [HourlyUsageBucket] = [],
        requests: [UsageRequestRecord] = []
    ) {
        self.timeRange = timeRange
        self.generatedAt = generatedAt
        self.totalRequests = totalRequests
        self.pricedRequests = pricedRequests
        self.unpricedRequests = unpricedRequests
        self.totalInputTokens = totalInputTokens
        self.totalOutputTokens = totalOutputTokens
        self.totalThinkingTokens = totalThinkingTokens
        self.totalCacheReadTokens = totalCacheReadTokens
        self.totalCacheWrite5mTokens = totalCacheWrite5mTokens
        self.totalCacheWrite1hTokens = totalCacheWrite1hTokens
        self.overallCacheHitRate = overallCacheHitRate
        self.weightedDecodeTokensPerSecond = weightedDecodeTokensPerSecond
        self.weightedE2ETokensPerSecond = weightedE2ETokensPerSecond
        self.weightedEstimatedTokensPerSecond = weightedEstimatedTokensPerSecond
        self.medianTTFTMs = medianTTFTMs
        self.totalCostUSD = totalCostUSD
        self.models = models
        self.dailyBuckets = dailyBuckets
        self.hourlyBuckets = hourlyBuckets
        self.requests = requests
    }

    public var totalCacheWriteTokens: Int64 {
        UsageTokenLimits.saturatingAdd(totalCacheWrite5mTokens, totalCacheWrite1hTokens)
    }

    public var totalPromptTokens: Int64 {
        let promptA = UsageTokenLimits.saturatingAdd(totalInputTokens, totalCacheReadTokens)
        return UsageTokenLimits.saturatingAdd(promptA, totalCacheWriteTokens)
    }

    public var totalTokens: Int64 {
        UsageTokenLimits.saturatingAdd(totalPromptTokens, totalOutputTokens)
    }

    public var isEmpty: Bool {
        totalRequests == 0
    }

    public var hasUnpricedTurns: Bool {
        unpricedRequests > 0
    }

    public func sortedModels(by sortKey: UsageModelSortKey) -> [ModelUsageSummary] {
        UsageAggregator.sortModels(models, by: sortKey)
    }

    public static func empty(
        timeRange: UsageTimeRange = .days7,
        generatedAt: Date = Date(timeIntervalSince1970: 0)
    ) -> UsageAggregateSnapshot {
        UsageAggregateSnapshot(
            timeRange: timeRange,
            generatedAt: generatedAt,
            totalRequests: 0,
            pricedRequests: 0,
            unpricedRequests: 0,
            totalInputTokens: 0,
            totalOutputTokens: 0,
            totalThinkingTokens: 0,
            totalCacheReadTokens: 0,
            totalCacheWrite5mTokens: 0,
            totalCacheWrite1hTokens: 0,
            overallCacheHitRate: nil,
            weightedDecodeTokensPerSecond: nil,
            weightedE2ETokensPerSecond: nil,
            medianTTFTMs: nil,
            totalCostUSD: 0,
            models: [],
            dailyBuckets: []
        )
    }

    /// Deterministic offline sample snapshot for `--gui-smoke` and `SnapshotRenderer` (zero disk/network IO).
    public static var smokeSample: UsageAggregateSnapshot {
        // Fixed reference timestamp: 2026-12-01T12:00:00Z
        let anchor = Date(timeIntervalSince1970: 1_796_126_400)
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt

        let turns: [RawUsageTurn] = [
            RawUsageTurn(
                conversationID: "smoke-conv-1",
                stepIndex: 1,
                timestamp: anchor.addingTimeInterval(-6 * 86_400),
                rawModelID: "gemini-4-argon-high",
                displayLabel: "Gemini 4 Argon (High)",
                inputTokens: 42_000,
                outputTokens: 3_200,
                thinkingTokens: 1_400,
                cacheReadTokens: 210_000,
                cacheWriteTokens: 0,
                ttftMs: 1_820,
                streamingMs: 26_500,
                hasNativeTiming: true,
                hasExplicitCacheFields: true
            ),
            RawUsageTurn(
                conversationID: "smoke-conv-1",
                stepIndex: 2,
                timestamp: anchor.addingTimeInterval(-5 * 86_400),
                rawModelID: "gemini-4-carbon",
                displayLabel: "Gemini 4 Carbon (High)",
                inputTokens: 31_500,
                outputTokens: 2_600,
                thinkingTokens: 1_100,
                cacheReadTokens: 165_000,
                cacheWriteTokens: 0,
                ttftMs: 2_140,
                streamingMs: 22_800,
                hasNativeTiming: true,
                hasExplicitCacheFields: true
            ),
            RawUsageTurn(
                conversationID: "smoke-conv-2",
                stepIndex: 1,
                timestamp: anchor.addingTimeInterval(-4 * 86_400),
                rawModelID: "claude-opus-4-6-thinking",
                displayLabel: "Claude Opus 4.6 (Thinking)",
                inputTokens: 18_400,
                outputTokens: 2_100,
                thinkingTokens: 900,
                cacheReadTokens: 145_000,
                cacheWriteTokens: 14_000,
                ttftMs: 2_450,
                streamingMs: 29_000,
                hasNativeTiming: true,
                hasExplicitCacheFields: true
            ),
            RawUsageTurn(
                conversationID: "smoke-conv-2",
                stepIndex: 2,
                timestamp: anchor.addingTimeInterval(-3 * 86_400),
                rawModelID: "claude-sonnet-4-6",
                displayLabel: "Claude Sonnet 4.6",
                inputTokens: 22_000,
                outputTokens: 1_850,
                thinkingTokens: 650,
                cacheReadTokens: 120_000,
                cacheWriteTokens: 11_000,
                ttftMs: 1_490,
                streamingMs: 19_200,
                hasNativeTiming: true,
                hasExplicitCacheFields: true
            ),
            RawUsageTurn(
                conversationID: "smoke-conv-3",
                stepIndex: 1,
                timestamp: anchor.addingTimeInterval(-2 * 86_400),
                rawModelID: "gemini-4-hydrogen-tiered-high",
                displayLabel: "Gemini 4 Hydrogen (High)",
                inputTokens: 38_000,
                outputTokens: 2_400,
                thinkingTokens: 800,
                cacheReadTokens: 195_000,
                cacheWriteTokens: 0,
                ttftMs: 780,
                streamingMs: 12_400,
                hasNativeTiming: true,
                hasExplicitCacheFields: true
            ),
            RawUsageTurn(
                conversationID: "smoke-conv-4",
                stepIndex: 1,
                timestamp: anchor.addingTimeInterval(-1 * 86_400),
                rawModelID: "gemini-4-neon-xhigh",
                displayLabel: "Gemini 4 Neon (XHigh)",
                inputTokens: 54_000,
                outputTokens: 4_800,
                thinkingTokens: 2_200,
                cacheReadTokens: 340_000,
                cacheWriteTokens: 0,
                ttftMs: 1_960,
                streamingMs: 34_200,
                hasNativeTiming: true,
                hasExplicitCacheFields: true
            ),
            RawUsageTurn(
                conversationID: "smoke-conv-5",
                stepIndex: 1,
                timestamp: anchor.addingTimeInterval(-3_600),
                rawModelID: "gemini-4-neon",
                displayLabel: "Gemini 4 Neon (High)",
                inputTokens: 28_500,
                outputTokens: 3_100,
                thinkingTokens: 1_250,
                cacheReadTokens: 260_000,
                cacheWriteTokens: 0,
                ttftMs: 1_640,
                streamingMs: 21_500,
                hasNativeTiming: true,
                hasExplicitCacheFields: true
            )
        ]

        return UsageAggregator.aggregate(
            turns: turns,
            catalog: BundledPricingSnapshot.defaultCatalog,
            timeRange: .days7,
            now: anchor,
            calendar: utc
        )
    }
}

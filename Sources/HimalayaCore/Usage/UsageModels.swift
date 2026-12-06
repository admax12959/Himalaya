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

/// Antigravity client surface derived from the actual collector scan root.
public enum UsageClientSurface: String, Sendable, Equatable, Hashable, Codable, CaseIterable, Identifiable {
    case antigravity = "antigravity"
    case antigravityCLI = "antigravity-cli"
    case antigravityIDE = "antigravity-ide"
    case antigravityACP = "antigravity-acp"
    case unknown = "unknown"

    public var id: String { rawValue }

    /// Derives the client surface from a scan root directory basename or `app_data_dir` value.
    public static func fromRootName(_ raw: String?) -> UsageClientSurface {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return .unknown
        }
        let component = URL(fileURLWithPath: trimmed).lastPathComponent.lowercased()
        switch component {
        case "antigravity":
            return .antigravity
        case "antigravity-cli":
            return .antigravityCLI
        case "antigravity-ide":
            return .antigravityIDE
        case "antigravity-acp":
            return .antigravityACP
        default:
            return .unknown
        }
    }
}

/// Read-only conversation metadata collected from `<root>/conversation_summaries.db`.
public struct UsageConversationMetadata: Sendable, Equatable, Hashable, Codable, Identifiable {
    public var id: String { conversationID }

    public let conversationID: String
    public let title: String?
    public let workspaceURI: String?
    public let parentConversationID: String?
    public let nestingDepth: Int
    public let agentName: String?
    public let clientSurface: UsageClientSurface

    public init(
        conversationID: String,
        title: String? = nil,
        workspaceURI: String? = nil,
        parentConversationID: String? = nil,
        nestingDepth: Int = 0,
        agentName: String? = nil,
        clientSurface: UsageClientSurface = .unknown
    ) {
        self.conversationID = conversationID
        self.title = title
        self.workspaceURI = workspaceURI
        self.parentConversationID = parentConversationID
        self.nestingDepth = max(0, nestingDepth)
        self.agentName = agentName
        self.clientSurface = clientSurface
    }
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
    public let generationIndex: Int?
    public let clientSurface: UsageClientSurface?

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
        responseID: String? = nil,
        generationIndex: Int? = nil,
        clientSurface: UsageClientSurface? = nil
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
        self.generationIndex = generationIndex
        self.clientSurface = clientSurface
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

/// Inclusive local civil date range (`yyyy-MM-dd`) for custom Usage time window selection (B1).
/// Automatically switches trend granularity: `dayCount <= 2` uses hourly buckets; `dayCount > 2` uses daily buckets.
public struct UsageCustomDateRange: Sendable, Equatable, Hashable, Codable {
    public let startDay: String
    public let endDay: String
    public let dayCount: Int

    /// True when the selected range spans 1 or 2 calendar days (`<= 48h` hourly trend).
    public var usesHourlyTrend: Bool {
        dayCount <= 2
    }

    public init?(startDay: String, endDay: String) {
        guard let startCivil = Self.parseCivilDay(startDay),
              let endCivil = Self.parseCivilDay(endDay),
              startCivil <= endCivil else {
            return nil
        }
        self.startDay = startDay
        self.endDay = endDay
        self.dayCount = Int(endCivil - startCivil) + 1
    }

    public init?(startDay: Date, endDay: Date, calendar: Calendar = .current) {
        let startKey = Self.formatDayKey(startDay, calendar: calendar)
        let endKey = Self.formatDayKey(endDay, calendar: calendar)
        self.init(startDay: startKey, endDay: endKey)
    }

    public static func singleDay(_ dayKey: String) -> UsageCustomDateRange? {
        UsageCustomDateRange(startDay: dayKey, endDay: dayKey)
    }

    public static func singleDay(_ date: Date, calendar: Calendar = .current) -> UsageCustomDateRange? {
        UsageCustomDateRange(startDay: date, endDay: date, calendar: calendar)
    }

    public func startDate(calendar: Calendar = .current) -> Date? {
        Self.dateFromDayKey(startDay, calendar: calendar)
    }

    public func endDateInclusive(calendar: Calendar = .current) -> Date? {
        Self.dateFromDayKey(endDay, calendar: calendar)
    }

    /// Half-open `[startOf(startDay), startOf(dayAfter(endDay)))` interval in `calendar`.
    public func dateInterval(calendar: Calendar = .current) -> DateInterval? {
        guard let start = Self.dateFromDayKey(startDay, calendar: calendar),
              let endStart = Self.dateFromDayKey(endDay, calendar: calendar),
              let endExclusive = calendar.date(byAdding: .day, value: 1, to: endStart),
              endExclusive > start else {
            return nil
        }
        return DateInterval(start: start, end: endExclusive)
    }

    private enum CodingKeys: String, CodingKey {
        case startDay
        case endDay
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let start = try container.decode(String.self, forKey: .startDay)
        let end = try container.decode(String.self, forKey: .endDay)
        guard let validated = UsageCustomDateRange(startDay: start, endDay: end) else {
            throw DecodingError.dataCorruptedError(
                forKey: .endDay,
                in: container,
                debugDescription: "Invalid UsageCustomDateRange: \(start)...\(end)"
            )
        }
        self = validated
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(startDay, forKey: .startDay)
        try container.encode(endDay, forKey: .endDay)
    }

    internal static func parseCivilDay(_ key: String) -> Int64? {
        let parts = key.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3,
              parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
              let year = Int(parts[0]),
              let month = Int(parts[1]),
              let day = Int(parts[2]),
              year >= 1970, year <= 9999,
              month >= 1, month <= 12,
              day >= 1, day <= daysInMonth(year: year, month: month) else {
            return nil
        }
        return unixDaysFromCivilDate(year: year, month: month, day: day)
    }

    private static func daysInMonth(year: Int, month: Int) -> Int {
        switch month {
        case 1, 3, 5, 7, 8, 10, 12: return 31
        case 4, 6, 9, 11: return 30
        case 2:
            let isLeap = (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
            return isLeap ? 29 : 28
        default: return 0
        }
    }

    private static func unixDaysFromCivilDate(year: Int, month: Int, day: Int) -> Int64 {
        var y = Int64(year)
        let m = Int64(month)
        let d = Int64(day)
        y -= (m <= 2 ? 1 : 0)
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let doy = (153 * (m + (m > 2 ? -3 : 9)) + 2) / 5 + d - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146_097 + doe - 719_468
    }

    internal static func formatDayKey(_ date: Date, calendar: Calendar) -> String {
        let comps = calendar.dateComponents([.year, .month, .day], from: date)
        let y = comps.year ?? 1970
        let m = comps.month ?? 1
        let d = comps.day ?? 1
        let yStr = y >= 1000 ? "\(y)" : String(format: "%04d", max(0, y))
        let mStr = m >= 10 ? "\(m)" : "0\(max(0, m))"
        let dStr = d >= 10 ? "\(d)" : "0\(max(0, d))"
        return "\(yStr)-\(mStr)-\(dStr)"
    }

    private static func dateFromDayKey(_ key: String, calendar: Calendar) -> Date? {
        let parts = key.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3,
              let year = Int(parts[0]),
              let month = Int(parts[1]),
              let day = Int(parts[2]),
              parseCivilDay(key) != nil else {
            return nil
        }
        var comps = DateComponents()
        comps.calendar = calendar
        comps.timeZone = calendar.timeZone
        comps.year = year
        comps.month = month
        comps.day = day
        comps.hour = 0
        comps.minute = 0
        comps.second = 0
        return calendar.date(from: comps)
    }
}

/// Unified active time window selection for the Usage workspace (`preset` or `custom` civil date range).
public enum UsageTimeWindowSelection: Sendable, Equatable, Hashable, Codable {
    case preset(UsageRangePreset)
    case custom(UsageCustomDateRange)

    public static func timeRange(_ timeRange: UsageTimeRange) -> UsageTimeWindowSelection {
        .preset(UsageRangePreset.from(timeRange))
    }

    public var isHourlyTrend: Bool {
        switch self {
        case .preset(let preset):
            return preset.isHourlyChart
        case .custom(let range):
            return range.usesHourlyTrend
        }
    }

    public var equivalentTimeRange: UsageTimeRange {
        switch self {
        case .preset(let preset):
            return preset.equivalentTimeRange
        case .custom(let range):
            if range.dayCount <= 2 { return .day24h }
            if range.dayCount <= 7 { return .days7 }
            if range.dayCount <= 30 { return .days30 }
            return .all
        }
    }

    public var preset: UsageRangePreset? {
        if case .preset(let p) = self { return p }
        return nil
    }

    public var customRange: UsageCustomDateRange? {
        if case .custom(let r) = self { return r }
        return nil
    }
}

/// Primary exploration lens inside the Usage Overview Explore/Attribution grid.
public enum UsageExploreLens: String, Sendable, Equatable, Hashable, Codable, CaseIterable, Identifiable {
    case scatter
    case activity

    public var id: String { rawValue }
}

/// Metric plotted by the Activity Rhythm heatmap cells (`cost` USD vs `tokens`).
public enum UsageHeatmapMetric: String, Sendable, Equatable, Hashable, Codable, CaseIterable, Identifiable {
    case cost
    case tokens

    public var id: String { rawValue }
}

/// Diagnostic filter chips in the Usage Requests tab (C9 & B8).
public enum UsageRequestDiagnosticFilter: String, Sendable, Equatable, Hashable, Codable, CaseIterable, Identifiable {
    case all
    case longContext
    case lowCache
    case highThinking
    case unpriced

    public var id: String { rawValue }
}

/// Explicit drill-down filter originating from either the 12-week calendar or 7×12 weekday-hour-pair heatmap.
public enum UsageHeatmapDrillFilter: Sendable, Equatable, Hashable, Codable {
    case calendarDay(dayKey: String)
    /// `weekday`: `0 = Monday ... 6 = Sunday`; `hourPairStart`: `0, 2, 4, ..., 22`.
    case weekdayHourPair(weekday: Int, hourPairStart: Int)
}

/// Mutually exclusive attribution drill-down filter in the Requests tab (model family, effort tier, or client surface).
public enum UsageRequestAttributionFilter: Sendable, Equatable, Hashable, Codable {
    case modelFamily(String)
    case effortTier(UsageEffortTier)
    case clientSurface(UsageClientSurface)
}

/// Single authoritative diagnostic threshold constants shared across trend alerts, request filters, and 5h calibration (C9).
public enum UsageDiagnosticThresholds {
    public static let lowCacheHitRateUpperBound: Double = 0.60
    public static let highThinkingShareLowerBound: Double = 0.50
    public static let longContextPromptTokenThreshold: Int64 = 200_000
    public static let minHistoricalBlocksForP90: Int = 3

    public static func isLowCache(cacheHitRate: Double?) -> Bool {
        guard let rate = cacheHitRate, rate.isFinite else { return false }
        return rate < lowCacheHitRateUpperBound
    }

    public static func isHighThinking(thinkingTokens: Int64?, outputTokens: Int64) -> Bool {
        guard let thinking = thinkingTokens, thinking >= 0, outputTokens > 0 else { return false }
        return (Double(thinking) / Double(outputTokens)) >= highThinkingShareLowerBound
    }

    public static func isLongContext(totalPromptTokens: Int64) -> Bool {
        totalPromptTokens > longContextPromptTokenThreshold
    }

    public static func isTrendAlert(longContextRequestCount: Int, cacheHitRate: Double?) -> Bool {
        longContextRequestCount > 0 || isLowCache(cacheHitRate: cacheHitRate)
    }
}

/// Resolved single trend bucket focus interval (C6) for strict request & session-trajectory filtering.
public struct UsageTrendBucketFocus: Sendable, Equatable, Hashable, Codable {
    public let bucketID: String
    public let interval: DateInterval
    public let isHourly: Bool

    public init(bucketID: String, interval: DateInterval, isHourly: Bool) {
        self.bucketID = bucketID
        self.interval = interval
        self.isHourly = isHourly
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
/// Decodes legacy `"models"` and any unknown persisted raw value gracefully to `.overview`.
public enum UsageViewTab: String, Sendable, Equatable, Hashable, Codable, CaseIterable, Identifiable {
    case overview
    case sessions
    case requests

    public var id: String { rawValue }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = (try? container.decode(String.self)) ?? ""
        self = UsageViewTab(rawValue: raw) ?? .overview
    }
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

/// Explicit physical regime of a request's primary speed measurement (H-PATE).
public enum UsageSpeedMeasurementKind: String, Sendable, Equatable, Hashable, Codable {
    /// Pure unbuffered streaming decode: `(outputTokens - 1) / (streamingMs / 1000)`.
    /// Qualified within the model's adaptive MAD physical envelope and included in pure-decode aggregates.
    case exactDecode
    /// Server-buffered burst, single-token response, or shared generation timing where pure decode time
    /// leaked into `ttftMs` or cannot be isolated; gracefully displays conserved E2E throughput
    /// `outputTokens / (totalDurationMs / 1000)` while remaining isolated from pure-decode aggregates.
    case bufferedE2E
    /// Missing native timing or non-positive total duration / zero output tokens (honest fail-closed `—`).
    case unmeasured
}

/// Explicit reason why a request's pure decode speed metric is excluded (honest telemetry boundary).
public enum UsageSpeedExclusionReason: String, Sendable, Equatable, Hashable, Codable {
    case noNativeTiming
    case missingTimingComponent
    case tooFewOutputTokens
    case tooShortStreamingDuration
    case implausibleBurstSpike
    case stalledDuration
    case sharedGenerationTiming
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
    public let estimatedSpeedExclusionReason: UsageSpeedExclusionReason?
    public let speedExclusionReason: UsageSpeedExclusionReason?
    public let speedMeasurementKind: UsageSpeedMeasurementKind
    public let costBreakdown: TurnCostBreakdown
    public let source: UsageTelemetrySource
    public let responseID: String?
    public let clientSurface: UsageClientSurface?
    public let effortTier: UsageEffortTier

    /// Conserved end-to-end throughput alias (`e2eTokensPerSecond`) kept zero-overhead for compatibility.
    public var estimatedTokensPerSecond: Double? { e2eTokensPerSecond }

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
        speedMeasurementKind: UsageSpeedMeasurementKind? = nil,
        costBreakdown: TurnCostBreakdown,
        source: UsageTelemetrySource,
        responseID: String?,
        clientSurface: UsageClientSurface? = nil,
        effortTier: UsageEffortTier = .standard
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
        let validDecode = decodeTokensPerSecond.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil }
        let resolvedE2E = (e2eTokensPerSecond ?? estimatedTokensPerSecond).flatMap { ($0.isFinite && $0 > 0) ? $0 : nil }
        self.decodeTokensPerSecond = validDecode
        self.e2eTokensPerSecond = resolvedE2E
        self.estimatedSpeedExclusionReason = estimatedSpeedExclusionReason
        self.speedExclusionReason = speedExclusionReason
        // Strictly derive `speedMeasurementKind` from validated metrics so contradictory states are unrepresentable.
        if validDecode != nil {
            self.speedMeasurementKind = .exactDecode
        } else if resolvedE2E != nil {
            self.speedMeasurementKind = .bufferedE2E
        } else {
            _ = speedMeasurementKind
            self.speedMeasurementKind = .unmeasured
        }
        self.costBreakdown = costBreakdown
        self.source = source
        self.responseID = responseID
        self.clientSurface = clientSurface
        self.effortTier = effortTier
    }

    private enum CodingKeys: String, CodingKey {
        case turnKey, timestamp, canonicalFamilyID, displayName, rawModelID, displayModelID
        case inputTokens, outputTokens, thinkingTokens, cacheReadTokens, cacheWrite5mTokens, cacheWrite1hTokens
        case totalPromptTokens, totalTokens, cacheHitRate, ttftMs, streamingMs, totalDurationMs
        case decodeTokensPerSecond, e2eTokensPerSecond, estimatedTokensPerSecond
        case estimatedSpeedExclusionReason, speedExclusionReason, speedMeasurementKind
        case costBreakdown, source, responseID, clientSurface, effortTier
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let decodeTPS = try c.decodeIfPresent(Double.self, forKey: .decodeTokensPerSecond)
        let e2eTPS = try c.decodeIfPresent(Double.self, forKey: .e2eTokensPerSecond)
        let legacyEstTPS = try c.decodeIfPresent(Double.self, forKey: .estimatedTokensPerSecond)
        let kind = try c.decodeIfPresent(UsageSpeedMeasurementKind.self, forKey: .speedMeasurementKind)
        let decodedRawModelID = try c.decode(String.self, forKey: .rawModelID)
        let decodedDisplayModelID = try c.decodeIfPresent(String.self, forKey: .displayModelID)
        let decodedEffort = try c.decodeIfPresent(UsageEffortTier.self, forKey: .effortTier)
            ?? ModelIDNormalizer.extractEffortTier(rawModelID: decodedRawModelID, displayLabel: decodedDisplayModelID)
        self.init(
            turnKey: try c.decode(TurnKey.self, forKey: .turnKey),
            timestamp: try c.decodeIfPresent(Date.self, forKey: .timestamp),
            canonicalFamilyID: try c.decode(String.self, forKey: .canonicalFamilyID),
            displayName: try c.decode(String.self, forKey: .displayName),
            rawModelID: decodedRawModelID,
            displayModelID: decodedDisplayModelID,
            inputTokens: try c.decode(Int64.self, forKey: .inputTokens),
            outputTokens: try c.decode(Int64.self, forKey: .outputTokens),
            thinkingTokens: try c.decodeIfPresent(Int64.self, forKey: .thinkingTokens),
            cacheReadTokens: try c.decode(Int64.self, forKey: .cacheReadTokens),
            cacheWrite5mTokens: try c.decode(Int64.self, forKey: .cacheWrite5mTokens),
            cacheWrite1hTokens: try c.decode(Int64.self, forKey: .cacheWrite1hTokens),
            totalPromptTokens: try c.decode(Int64.self, forKey: .totalPromptTokens),
            totalTokens: try c.decode(Int64.self, forKey: .totalTokens),
            cacheHitRate: try c.decodeIfPresent(Double.self, forKey: .cacheHitRate),
            ttftMs: try c.decodeIfPresent(Int64.self, forKey: .ttftMs),
            streamingMs: try c.decodeIfPresent(Int64.self, forKey: .streamingMs),
            totalDurationMs: try c.decodeIfPresent(Int64.self, forKey: .totalDurationMs),
            decodeTokensPerSecond: decodeTPS,
            e2eTokensPerSecond: e2eTPS,
            estimatedTokensPerSecond: legacyEstTPS,
            estimatedSpeedExclusionReason: try c.decodeIfPresent(UsageSpeedExclusionReason.self, forKey: .estimatedSpeedExclusionReason),
            speedExclusionReason: try c.decodeIfPresent(UsageSpeedExclusionReason.self, forKey: .speedExclusionReason),
            speedMeasurementKind: kind,
            costBreakdown: try c.decode(TurnCostBreakdown.self, forKey: .costBreakdown),
            source: try c.decode(UsageTelemetrySource.self, forKey: .source),
            responseID: try c.decodeIfPresent(String.self, forKey: .responseID),
            clientSurface: try c.decodeIfPresent(UsageClientSurface.self, forKey: .clientSurface),
            effortTier: decodedEffort
        )
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(turnKey, forKey: .turnKey)
        try c.encodeIfPresent(timestamp, forKey: .timestamp)
        try c.encode(canonicalFamilyID, forKey: .canonicalFamilyID)
        try c.encode(displayName, forKey: .displayName)
        try c.encode(rawModelID, forKey: .rawModelID)
        try c.encodeIfPresent(displayModelID, forKey: .displayModelID)
        try c.encode(inputTokens, forKey: .inputTokens)
        try c.encode(outputTokens, forKey: .outputTokens)
        try c.encodeIfPresent(thinkingTokens, forKey: .thinkingTokens)
        try c.encode(cacheReadTokens, forKey: .cacheReadTokens)
        try c.encode(cacheWrite5mTokens, forKey: .cacheWrite5mTokens)
        try c.encode(cacheWrite1hTokens, forKey: .cacheWrite1hTokens)
        try c.encode(totalPromptTokens, forKey: .totalPromptTokens)
        try c.encode(totalTokens, forKey: .totalTokens)
        try c.encodeIfPresent(cacheHitRate, forKey: .cacheHitRate)
        try c.encodeIfPresent(ttftMs, forKey: .ttftMs)
        try c.encodeIfPresent(streamingMs, forKey: .streamingMs)
        try c.encodeIfPresent(totalDurationMs, forKey: .totalDurationMs)
        try c.encodeIfPresent(decodeTokensPerSecond, forKey: .decodeTokensPerSecond)
        try c.encodeIfPresent(e2eTokensPerSecond, forKey: .e2eTokensPerSecond)
        try c.encodeIfPresent(estimatedSpeedExclusionReason, forKey: .estimatedSpeedExclusionReason)
        try c.encodeIfPresent(speedExclusionReason, forKey: .speedExclusionReason)
        try c.encode(speedMeasurementKind, forKey: .speedMeasurementKind)
        try c.encode(costBreakdown, forKey: .costBreakdown)
        try c.encode(source, forKey: .source)
        try c.encodeIfPresent(responseID, forKey: .responseID)
        try c.encodeIfPresent(clientSurface, forKey: .clientSurface)
        try c.encode(effortTier, forKey: .effortTier)
    }

    /// Primary display throughput under H-PATE Scheme A:
    /// - `.exactDecode`: pure decode speed `(N - 1) / (streamingMs / 1000)`
    /// - `.bufferedE2E`: conserved E2E speed `N / (totalDurationMs / 1000)`
    /// - `.unmeasured`: `nil`
    public var primaryTokensPerSecond: Double? {
        switch speedMeasurementKind {
        case .exactDecode:
            return decodeTokensPerSecond
        case .bufferedE2E:
            return e2eTokensPerSecond
        case .unmeasured:
            return nil
        }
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

    /// Conserved weighted E2E speed alias (`e2eTokensPerSecond`) kept zero-overhead for compatibility.
    public var estimatedTokensPerSecond: Double? { e2eTokensPerSecond }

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
        self.e2eTokensPerSecond = e2eTokensPerSecond ?? estimatedTokensPerSecond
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

    /// Primary display speed for the model summary table: pure weighted decode speed,
    /// gracefully falling back to conserved weighted E2E speed when all turns were server-buffered.
    public var primaryTokensPerSecond: Double? {
        decodeTokensPerSecond ?? e2eTokensPerSecond
    }

    /// True when the model's primary display speed falls back to conserved E2E throughput.
    public var isPrimarySpeedBufferedFallback: Bool {
        decodeTokensPerSecond == nil && e2eTokensPerSecond != nil
    }

    public var totalPromptTokens: Int64 {
        let promptA = UsageTokenLimits.saturatingAdd(inputTokens, cacheReadTokens)
        return UsageTokenLimits.saturatingAdd(promptA, cacheWriteTokens)
    }

    public var totalTokens: Int64 {
        UsageTokenLimits.saturatingAdd(totalPromptTokens, outputTokens)
    }
}

/// Hourly aggregated bucket keyed by local `"YYYY-MM-DDTHH"` for `当天` / `24H` / `<=2d` trend charts.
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
    public let pricedRequestCount: Int
    public let unpricedRequestCount: Int
    public let longContextRequestCount: Int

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
        totalCostUSD: Decimal,
        pricedRequestCount: Int = 0,
        unpricedRequestCount: Int = 0,
        longContextRequestCount: Int = 0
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
        self.pricedRequestCount = max(0, pricedRequestCount)
        self.unpricedRequestCount = max(0, unpricedRequestCount)
        self.longContextRequestCount = max(0, longContextRequestCount)
    }

    public var cacheHitRate: Double? {
        let cacheable = UsageTokenLimits.saturatingAdd(
            UsageTokenLimits.saturatingAdd(inputTokens, cacheWriteTokens),
            cacheReadTokens
        )
        guard cacheable > 0 else { return nil }
        return Double(cacheReadTokens) / Double(cacheable)
    }

    public var isAlert: Bool {
        UsageDiagnosticThresholds.isTrendAlert(
            longContextRequestCount: longContextRequestCount,
            cacheHitRate: cacheHitRate
        )
    }

    public var pricingCoverage: UsagePricingCoverageState {
        UsagePricingCoverageState.derive(pricedCount: pricedRequestCount, unpricedCount: unpricedRequestCount)
    }

    public var hasUnpricedTurns: Bool {
        unpricedRequestCount > 0
    }

    public var isCompletelyUnpriced: Bool {
        requestCount > 0 && pricedRequestCount == 0
    }

    public func focusInterval(calendar: Calendar = .current) -> DateInterval {
        let end = calendar.date(byAdding: .hour, value: 1, to: hourStart) ?? hourStart.addingTimeInterval(3_600)
        return DateInterval(start: hourStart, end: max(hourStart.addingTimeInterval(1), end))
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
    public let longContextRequestCount: Int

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
        unpricedRequestCount: Int,
        longContextRequestCount: Int = 0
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
        self.pricedRequestCount = max(0, pricedRequestCount)
        self.unpricedRequestCount = max(0, unpricedRequestCount)
        self.longContextRequestCount = max(0, longContextRequestCount)
    }

    public var cacheHitRate: Double? {
        let cacheable = UsageTokenLimits.saturatingAdd(
            UsageTokenLimits.saturatingAdd(inputTokens, cacheWriteTokens),
            cacheReadTokens
        )
        guard cacheable > 0 else { return nil }
        return Double(cacheReadTokens) / Double(cacheable)
    }

    public var isAlert: Bool {
        UsageDiagnosticThresholds.isTrendAlert(
            longContextRequestCount: longContextRequestCount,
            cacheHitRate: cacheHitRate
        )
    }

    public var pricingCoverage: UsagePricingCoverageState {
        UsagePricingCoverageState.derive(pricedCount: pricedRequestCount, unpricedCount: unpricedRequestCount)
    }

    public var hasUnpricedTurns: Bool {
        unpricedRequestCount > 0
    }

    public var isCompletelyUnpriced: Bool {
        requestCount > 0 && pricedRequestCount == 0
    }

    public func focusInterval(calendar: Calendar = .current) -> DateInterval {
        if let dayInterval = calendar.dateInterval(of: .day, for: dayStart), dayInterval.duration > 0 {
            return dayInterval
        }
        let end = calendar.date(byAdding: .day, value: 1, to: dayStart) ?? dayStart.addingTimeInterval(86_400)
        return DateInterval(start: dayStart, end: max(dayStart.addingTimeInterval(1), end))
    }
}

/// Explicit availability state of read-only `conversation_summaries.db` metadata.
/// Replaces implicit boolean/empty checks so UI degradation paths are exhaustive and fail-closed.
public enum UsageMetadataAvailability: Sendable, Equatable, Hashable, Codable {
    case available(summaryCount: Int)
    case unavailable

    public var isAvailable: Bool {
        if case .available = self { return true }
        return false
    }

    public var summaryCount: Int {
        if case .available(let count) = self { return max(0, count) }
        return 0
    }

    public static func from(summaryCount: Int) -> UsageMetadataAvailability {
        summaryCount > 0 ? .available(summaryCount: summaryCount) : .unavailable
    }
}

/// Explicit fail-closed pricing coverage state eliminating implicit `pricedRequests == 0` checks.
public enum UsagePricingCoverageState: Sendable, Equatable, Hashable, Codable {
    case allPriced
    case partiallyPriced(pricedCount: Int, unpricedCount: Int)
    case completelyUnpriced
    case empty

    public var hasPricedData: Bool {
        switch self {
        case .allPriced, .partiallyPriced:
            return true
        case .completelyUnpriced, .empty:
            return false
        }
    }

    public static func derive(pricedCount: Int, unpricedCount: Int) -> UsagePricingCoverageState {
        let priced = max(0, pricedCount)
        let unpriced = max(0, unpricedCount)
        if priced == 0 && unpriced == 0 {
            return .empty
        }
        if priced == 0 {
            return .completelyUnpriced
        }
        if unpriced == 0 {
            return .allPriced
        }
        return .partiallyPriced(pricedCount: priced, unpricedCount: unpriced)
    }
}

/// FinOps & cache economics summary computed with exact `Decimal` arithmetic.
public struct UsageFinOpsSummary: Sendable, Equatable, Hashable, Codable {
    /// Explicit pricing coverage state for fail-closed FinOps ledger display.
    public let pricingCoverage: UsagePricingCoverageState
    /// Signed net USD saved by prompt caching:
    /// baseline uncached prompt cost at each turn's effective input rate minus actual prompt cost
    /// (`inputUSD + cacheReadUSD + cacheWrite5mUSD + cacheWrite1hUSD`).
    /// May be negative when cache write overhead outweighs cache read savings.
    public let cacheNetSavingsUSD: Decimal
    /// Exact extra USD paid due to `>200K` (above-threshold) tiered rates relative to base-tier rates.
    public let longContextSurchargeUSD: Decimal
    /// Count of requests billed under above-threshold (`usedAboveThresholdRates == true`) rates.
    public let longContextRequestCount: Int
    /// Share of requests in the active window billed under above-threshold rates (`0...1`).
    public let longContextRequestShare: Double
    /// Total reasoning/thinking tokens (already included inside `outputTokens`; never double-billed).
    public let thinkingTokens: Int64
    /// Visible non-thinking output tokens (`max(0, totalOutputTokens - thinkingTokens)`).
    public let visibleOutputTokens: Int64
    /// Share of total output tokens spent on reasoning/thinking (`nil` when `totalOutputTokens == 0` or `thinkingReportedRequestCount == 0`).
    public let thinkingShareOfOutput: Double?
    /// Exact USD itemized across fresh input, output, cache reads, and cache writes (5m + 1h).
    public let freshInputUSD: Decimal
    public let outputUSD: Decimal
    public let cacheReadUSD: Decimal
    public let cacheWriteUSD: Decimal
    /// Peak single-request prompt token count in the active window and its root session ID (B6).
    public let maxPromptTokens: Int64
    public let peakPromptSessionID: String?
    /// Window-wide subagent rollup metrics for Habit Track 3 (B6).
    public let totalSubagentCount: Int
    public let subagentCostShare: Double
    public let subagentAmplificationRatio: Double?
    /// Count of requests that explicitly reported `thinkingTokens != nil` (C7).
    public let thinkingReportedRequestCount: Int
    /// Exact priced/unpriced counts for C5 Scheme A Fail-Closed isolation.
    public let pricedRequestCount: Int
    public let unpricedRequestCount: Int

    public init(
        cacheNetSavingsUSD: Decimal = 0,
        longContextSurchargeUSD: Decimal = 0,
        longContextRequestCount: Int = 0,
        longContextRequestShare: Double = 0,
        thinkingTokens: Int64 = 0,
        visibleOutputTokens: Int64 = 0,
        thinkingShareOfOutput: Double? = nil,
        freshInputUSD: Decimal = 0,
        outputUSD: Decimal = 0,
        cacheReadUSD: Decimal = 0,
        cacheWriteUSD: Decimal = 0,
        pricingCoverage: UsagePricingCoverageState = .empty,
        maxPromptTokens: Int64 = 0,
        peakPromptSessionID: String? = nil,
        totalSubagentCount: Int = 0,
        subagentCostShare: Double = 0,
        subagentAmplificationRatio: Double? = nil,
        thinkingReportedRequestCount: Int = 0,
        pricedRequestCount: Int? = nil,
        unpricedRequestCount: Int? = nil
    ) {
        self.pricingCoverage = pricingCoverage
        self.cacheNetSavingsUSD = cacheNetSavingsUSD
        self.longContextSurchargeUSD = longContextSurchargeUSD
        self.longContextRequestCount = longContextRequestCount
        self.longContextRequestShare = longContextRequestShare
        self.thinkingTokens = thinkingTokens
        self.visibleOutputTokens = visibleOutputTokens
        self.thinkingShareOfOutput = thinkingShareOfOutput
        self.freshInputUSD = freshInputUSD
        self.outputUSD = outputUSD
        self.cacheReadUSD = cacheReadUSD
        self.cacheWriteUSD = cacheWriteUSD
        self.maxPromptTokens = max(0, maxPromptTokens)
        self.peakPromptSessionID = peakPromptSessionID
        self.totalSubagentCount = max(0, totalSubagentCount)
        self.subagentCostShare = subagentCostShare.isFinite ? min(max(subagentCostShare, 0.0), 1.0) : 0.0
        self.subagentAmplificationRatio = subagentAmplificationRatio.flatMap { ($0.isFinite && $0 >= 0) ? $0 : nil }
        self.thinkingReportedRequestCount = max(0, thinkingReportedRequestCount)
        switch pricingCoverage {
        case .partiallyPriced(let p, let u):
            self.pricedRequestCount = pricedRequestCount ?? p
            self.unpricedRequestCount = unpricedRequestCount ?? u
        case .allPriced:
            self.pricedRequestCount = pricedRequestCount ?? 0
            self.unpricedRequestCount = unpricedRequestCount ?? 0
        case .completelyUnpriced:
            self.pricedRequestCount = pricedRequestCount ?? 0
            self.unpricedRequestCount = unpricedRequestCount ?? 0
        case .empty:
            self.pricedRequestCount = pricedRequestCount ?? 0
            self.unpricedRequestCount = unpricedRequestCount ?? 0
        }
    }

    public static let empty = UsageFinOpsSummary()

    /// C5 Scheme A: True when any unpriced turn is present (`partiallyPriced` or `completelyUnpriced`).
    public var hasUnpricedIsolation: Bool {
        switch pricingCoverage {
        case .partiallyPriced, .completelyUnpriced:
            return true
        case .allPriced, .empty:
            return false
        }
    }

    /// C5 Scheme A Fail-Closed cache net savings (`nil` unless `.allPriced`).
    public var effectiveCacheNetSavingsUSD: Decimal? {
        pricingCoverage == .allPriced ? cacheNetSavingsUSD : nil
    }

    /// C5 Scheme A Fail-Closed >200K surcharge (`nil` unless `.allPriced`).
    public var effectiveLongContextSurchargeUSD: Decimal? {
        pricingCoverage == .allPriced ? longContextSurchargeUSD : nil
    }

    /// C7 Fail-Closed thinking share (`nil` when `thinkingReportedRequestCount == 0`).
    public var effectiveThinkingShareOfOutput: Double? {
        thinkingReportedRequestCount > 0 ? thinkingShareOfOutput : nil
    }
}

/// Exact 4-bucket cost & token anatomy (`freshInput`, `cacheRead`, `cacheWrite`, `output` + `thinkingTokens`).
///
/// Conservation invariant:
/// `freshInputCostUSD + cacheReadCostUSD + cacheWriteCostUSD + outputCostUSD == totalCostUSD`.
/// Under `partiallyPriced` (C5 Scheme A), `priced*Tokens` isolate strictly the priced subset so the
/// 4-bucket cost spectrum matches `totalCostUSD` with consistent priced-only token denominators.
/// Note: `outputTokens` already includes `thinkingTokens` under Antigravity's additive token contract;
/// `thinkingTokens` is exposed strictly as an informational subset and is never double-billed.
public struct UsageCostAnatomy: Sendable, Equatable, Hashable, Codable {
    public let freshInputTokens: Int64
    public let freshInputCostUSD: Decimal
    public let cacheReadTokens: Int64
    public let cacheReadCostUSD: Decimal
    public let cacheWriteTokens: Int64
    public let cacheWriteCostUSD: Decimal
    public let outputTokens: Int64
    public let outputCostUSD: Decimal
    public let thinkingTokens: Int64
    public let totalCostUSD: Decimal
    public let pricedFreshInputTokens: Int64
    public let pricedCacheReadTokens: Int64
    public let pricedCacheWriteTokens: Int64
    public let pricedOutputTokens: Int64
    public let pricedThinkingTokens: Int64
    public let pricedRequestCount: Int
    public let unpricedRequestCount: Int

    public init(
        freshInputTokens: Int64 = 0,
        freshInputCostUSD: Decimal = 0,
        cacheReadTokens: Int64 = 0,
        cacheReadCostUSD: Decimal = 0,
        cacheWriteTokens: Int64 = 0,
        cacheWriteCostUSD: Decimal = 0,
        outputTokens: Int64 = 0,
        outputCostUSD: Decimal = 0,
        thinkingTokens: Int64 = 0,
        pricedFreshInputTokens: Int64? = nil,
        pricedCacheReadTokens: Int64? = nil,
        pricedCacheWriteTokens: Int64? = nil,
        pricedOutputTokens: Int64? = nil,
        pricedThinkingTokens: Int64? = nil,
        pricedRequestCount: Int = 0,
        unpricedRequestCount: Int = 0
    ) {
        let clampedFresh = max(0, freshInputTokens)
        let clampedCR = max(0, cacheReadTokens)
        let clampedCW = max(0, cacheWriteTokens)
        let clampedOut = max(0, outputTokens)
        let clampedThink = max(0, thinkingTokens)

        self.freshInputTokens = clampedFresh
        self.freshInputCostUSD = freshInputCostUSD
        self.cacheReadTokens = clampedCR
        self.cacheReadCostUSD = cacheReadCostUSD
        self.cacheWriteTokens = clampedCW
        self.cacheWriteCostUSD = cacheWriteCostUSD
        self.outputTokens = clampedOut
        self.outputCostUSD = outputCostUSD
        self.thinkingTokens = clampedThink
        self.pricedFreshInputTokens = max(0, pricedFreshInputTokens ?? clampedFresh)
        self.pricedCacheReadTokens = max(0, pricedCacheReadTokens ?? clampedCR)
        self.pricedCacheWriteTokens = max(0, pricedCacheWriteTokens ?? clampedCW)
        self.pricedOutputTokens = max(0, pricedOutputTokens ?? clampedOut)
        self.pricedThinkingTokens = max(0, pricedThinkingTokens ?? clampedThink)
        self.pricedRequestCount = max(0, pricedRequestCount)
        self.unpricedRequestCount = max(0, unpricedRequestCount)
        var sum = freshInputCostUSD
        if !cacheReadCostUSD.isZero { sum += cacheReadCostUSD }
        if !cacheWriteCostUSD.isZero { sum += cacheWriteCostUSD }
        if !outputCostUSD.isZero { sum += outputCostUSD }
        self.totalCostUSD = sum
    }

    public static let zero = UsageCostAnatomy()

    public var pricingCoverage: UsagePricingCoverageState {
        UsagePricingCoverageState.derive(pricedCount: pricedRequestCount, unpricedCount: unpricedRequestCount)
    }

    public var hasUnpricedTurns: Bool {
        unpricedRequestCount > 0
    }

    public var pricedTotalTokens: Int64 {
        let promptA = UsageTokenLimits.saturatingAdd(pricedFreshInputTokens, pricedCacheReadTokens)
        let prompt = UsageTokenLimits.saturatingAdd(promptA, pricedCacheWriteTokens)
        return UsageTokenLimits.saturatingAdd(prompt, pricedOutputTokens)
    }

    /// Priced-only 4-bucket anatomy view for C5 Scheme A spectrum rendering (`partiallyPriced` isolates unpriced tokens).
    public var pricedSubsetAnatomy: UsageCostAnatomy {
        UsageCostAnatomy(
            freshInputTokens: pricedFreshInputTokens,
            freshInputCostUSD: freshInputCostUSD,
            cacheReadTokens: pricedCacheReadTokens,
            cacheReadCostUSD: cacheReadCostUSD,
            cacheWriteTokens: pricedCacheWriteTokens,
            cacheWriteCostUSD: cacheWriteCostUSD,
            outputTokens: pricedOutputTokens,
            outputCostUSD: outputCostUSD,
            thinkingTokens: pricedThinkingTokens,
            pricedFreshInputTokens: pricedFreshInputTokens,
            pricedCacheReadTokens: pricedCacheReadTokens,
            pricedCacheWriteTokens: pricedCacheWriteTokens,
            pricedOutputTokens: pricedOutputTokens,
            pricedThinkingTokens: pricedThinkingTokens,
            pricedRequestCount: pricedRequestCount,
            unpricedRequestCount: 0
        )
    }

    public var totalTokens: Int64 {
        let promptA = UsageTokenLimits.saturatingAdd(freshInputTokens, cacheReadTokens)
        let prompt = UsageTokenLimits.saturatingAdd(promptA, cacheWriteTokens)
        return UsageTokenLimits.saturatingAdd(prompt, outputTokens)
    }

    public var visibleOutputTokens: Int64 {
        max(Int64(0), outputTokens - thinkingTokens)
    }

    public var thinkingShareOfOutput: Double? {
        guard outputTokens > 0 else { return nil }
        return min(1.0, max(0.0, Double(thinkingTokens) / Double(outputTokens)))
    }

    public var freshInputShare: Double {
        Self.share(of: freshInputCostUSD, in: totalCostUSD)
    }

    public var cacheReadShare: Double {
        Self.share(of: cacheReadCostUSD, in: totalCostUSD)
    }

    public var cacheWriteShare: Double {
        Self.share(of: cacheWriteCostUSD, in: totalCostUSD)
    }

    public var outputShare: Double {
        Self.share(of: outputCostUSD, in: totalCostUSD)
    }

    private static func share(of part: Decimal, in total: Decimal) -> Double {
        let totalDouble = UsageAggregator.decimalToDouble(total)
        guard totalDouble > 0 else { return 0.0 }
        let partDouble = UsageAggregator.decimalToDouble(part)
        let raw = partDouble / totalDouble
        guard raw.isFinite else { return 0.0 }
        return min(max(raw, 0.0), 1.0)
    }
}

/// Per-session attribution slice grouped by `(canonicalModelID, effortTier)`.
public struct UsageSessionModelSlice: Sendable, Equatable, Hashable, Codable, Identifiable {
    public let id: String
    public let canonicalModelID: String
    public let displayName: String
    public let effortTier: UsageEffortTier
    public let requestCount: Int
    public let totalTokens: Int64
    public let estimatedCostUSD: Decimal
    public let costShare: Double
    public let thinkingTokens: Int64
    public let outputTokens: Int64

    public init(
        canonicalModelID: String,
        displayName: String,
        effortTier: UsageEffortTier,
        requestCount: Int,
        totalTokens: Int64,
        estimatedCostUSD: Decimal,
        costShare: Double,
        thinkingTokens: Int64,
        outputTokens: Int64
    ) {
        self.id = "\(canonicalModelID)|\(effortTier.rawValue)"
        self.canonicalModelID = canonicalModelID
        self.displayName = displayName
        self.effortTier = effortTier
        self.requestCount = max(0, requestCount)
        self.totalTokens = max(0, totalTokens)
        self.estimatedCostUSD = estimatedCostUSD
        self.costShare = costShare.isFinite ? min(max(costShare, 0.0), 1.0) : 0.0
        self.thinkingTokens = max(0, thinkingTokens)
        self.outputTokens = max(0, outputTokens)
    }
}

/// Ordered per-step point inside a session tree for context growth & cost curve inspection.
public struct UsageSessionStepPoint: Sendable, Equatable, Hashable, Codable, Identifiable {
    public var id: String { "\(conversationID)#\(stepIndex)" }

    public let conversationID: String
    public let stepIndex: Int
    public let timestamp: Date?
    public let totalPromptTokens: Int64
    public let outputTokens: Int64
    public let costUSD: Decimal
    public let cacheHitRate: Double?
    public let usedAboveThreshold: Bool
    public let modelDisplayName: String
    public let isSubagent: Bool
    public let agentName: String?

    public init(
        conversationID: String,
        stepIndex: Int,
        timestamp: Date?,
        totalPromptTokens: Int64,
        outputTokens: Int64,
        costUSD: Decimal,
        cacheHitRate: Double?,
        usedAboveThreshold: Bool,
        modelDisplayName: String,
        isSubagent: Bool,
        agentName: String? = nil
    ) {
        self.conversationID = conversationID
        self.stepIndex = stepIndex
        self.timestamp = timestamp
        self.totalPromptTokens = totalPromptTokens
        self.outputTokens = outputTokens
        self.costUSD = costUSD
        self.cacheHitRate = cacheHitRate
        self.usedAboveThreshold = usedAboveThreshold
        self.modelDisplayName = modelDisplayName
        self.isSubagent = isSubagent
        self.agentName = agentName
    }
}

/// Descendant subagent / Swarm worker node rolled up inside a `UsageSessionTreeSummary`.
public struct UsageSubagentNode: Sendable, Equatable, Hashable, Codable, Identifiable {
    public var id: String { conversationID }

    public let conversationID: String
    public let agentName: String
    public let nestingDepth: Int
    public let requestCount: Int
    public let totalTokens: Int64
    public let totalCostUSD: Decimal
    public let cacheHitRate: Double?
    public let modelsUsed: [String]

    public init(
        conversationID: String,
        agentName: String,
        nestingDepth: Int,
        requestCount: Int,
        totalTokens: Int64,
        totalCostUSD: Decimal,
        cacheHitRate: Double?,
        modelsUsed: [String]
    ) {
        self.conversationID = conversationID
        self.agentName = agentName
        self.nestingDepth = nestingDepth
        self.requestCount = requestCount
        self.totalTokens = totalTokens
        self.totalCostUSD = totalCostUSD
        self.cacheHitRate = cacheHitRate
        self.modelsUsed = modelsUsed
    }
}

/// Root conversation tree rolling up the root session plus all descendant subagents / Swarm workers.
public struct UsageSessionTreeSummary: Sendable, Equatable, Hashable, Codable, Identifiable {
    public var id: String { rootConversationID }

    public let rootConversationID: String
    public let title: String
    public let workspaceName: String
    public let workspacePath: String?
    public let clientSurface: UsageClientSurface
    public let startedAt: Date?
    public let lastActivityAt: Date?
    public let activeDurationSeconds: TimeInterval
    public let requestCount: Int
    public let rootRequestCount: Int
    public let subagentCount: Int
    public let subagentRequestCount: Int
    public let totalTokens: Int64
    public let totalPromptTokens: Int64
    public let totalOutputTokens: Int64
    public let totalThinkingTokens: Int64
    public let cacheHitRate: Double?
    public let totalCostUSD: Decimal
    public let rootCostUSD: Decimal
    public let subagentCostUSD: Decimal
    public let subagentCostShare: Double
    public let subagentAmplificationRatio: Double?
    public let longContextRequestCount: Int
    public let firstLongContextStepIndex: Int?
    public let maxPromptTokens: Int64
    public let primaryModelFamilyID: String
    public let primaryModelName: String
    public let modelsUsed: [String]
    public let subagents: [UsageSubagentNode]
    public let stepTrajectory: [UsageSessionStepPoint]
    public let costAnatomy: UsageCostAnatomy
    public let modelBreakdown: [UsageSessionModelSlice]
    public let cacheWriteTokens: Int64
    public let freshInputTokens: Int64
    public let thinkingTokens: Int64
    public let pricedRequestCount: Int

    public init(
        rootConversationID: String,
        title: String,
        workspaceName: String,
        workspacePath: String?,
        clientSurface: UsageClientSurface,
        startedAt: Date?,
        lastActivityAt: Date?,
        activeDurationSeconds: TimeInterval,
        requestCount: Int,
        rootRequestCount: Int,
        subagentCount: Int,
        subagentRequestCount: Int,
        totalTokens: Int64,
        totalPromptTokens: Int64,
        totalOutputTokens: Int64,
        totalThinkingTokens: Int64,
        cacheHitRate: Double?,
        totalCostUSD: Decimal,
        rootCostUSD: Decimal,
        subagentCostUSD: Decimal,
        subagentCostShare: Double,
        subagentAmplificationRatio: Double?,
        longContextRequestCount: Int,
        firstLongContextStepIndex: Int? = nil,
        maxPromptTokens: Int64,
        primaryModelFamilyID: String,
        primaryModelName: String,
        modelsUsed: [String],
        subagents: [UsageSubagentNode],
        stepTrajectory: [UsageSessionStepPoint],
        costAnatomy: UsageCostAnatomy = .zero,
        modelBreakdown: [UsageSessionModelSlice] = [],
        cacheWriteTokens: Int64 = 0,
        freshInputTokens: Int64 = 0,
        thinkingTokens: Int64? = nil,
        pricedRequestCount: Int = 0
    ) {
        self.rootConversationID = rootConversationID
        self.title = title
        self.workspaceName = workspaceName
        self.workspacePath = workspacePath
        self.clientSurface = clientSurface
        self.startedAt = startedAt
        self.lastActivityAt = lastActivityAt
        self.activeDurationSeconds = activeDurationSeconds
        self.requestCount = requestCount
        self.rootRequestCount = rootRequestCount
        self.subagentCount = subagentCount
        self.subagentRequestCount = subagentRequestCount
        self.totalTokens = totalTokens
        self.totalPromptTokens = totalPromptTokens
        self.totalOutputTokens = totalOutputTokens
        self.totalThinkingTokens = totalThinkingTokens
        self.cacheHitRate = cacheHitRate
        self.totalCostUSD = totalCostUSD
        self.rootCostUSD = rootCostUSD
        self.subagentCostUSD = subagentCostUSD
        self.subagentCostShare = subagentCostShare
        self.subagentAmplificationRatio = subagentAmplificationRatio
        self.longContextRequestCount = longContextRequestCount
        self.firstLongContextStepIndex = firstLongContextStepIndex
        self.maxPromptTokens = maxPromptTokens
        self.primaryModelFamilyID = primaryModelFamilyID
        self.primaryModelName = primaryModelName
        self.modelsUsed = modelsUsed
        self.subagents = subagents
        self.stepTrajectory = stepTrajectory
        self.costAnatomy = costAnatomy
        self.modelBreakdown = modelBreakdown
        self.cacheWriteTokens = max(0, cacheWriteTokens)
        self.freshInputTokens = max(0, freshInputTokens)
        self.thinkingTokens = max(0, thinkingTokens ?? totalThinkingTokens)
        self.pricedRequestCount = max(0, pricedRequestCount)
    }

    public var unpricedRequestCount: Int {
        max(0, requestCount - pricedRequestCount)
    }

    /// Returns the highest-cost steps in this session deterministically (sorted by `costUSD` desc,
    /// `totalPromptTokens` desc, `stepIndex` asc, `conversationID` asc).
    public func topStepsByCost(limit: Int = 5) -> [UsageSessionStepPoint] {
        guard limit > 0, !stepTrajectory.isEmpty else { return [] }
        let sorted = stepTrajectory.sorted { lhs, rhs in
            if lhs.costUSD != rhs.costUSD { return lhs.costUSD > rhs.costUSD }
            if lhs.totalPromptTokens != rhs.totalPromptTokens { return lhs.totalPromptTokens > rhs.totalPromptTokens }
            if lhs.stepIndex != rhs.stepIndex { return lhs.stepIndex < rhs.stepIndex }
            return lhs.conversationID < rhs.conversationID
        }
        return Array(sorted.prefix(limit))
    }
}

/// Workspace / project attribution summary with Swarm child worktrees rolled into their root repository.
public struct UsageWorkspaceSummary: Sendable, Equatable, Hashable, Codable, Identifiable {
    public var id: String { workspaceID }

    public let workspaceID: String
    public let displayName: String
    public let canonicalPath: String?
    public let isUnassigned: Bool
    public let sessionCount: Int
    public let subagentCount: Int
    public let requestCount: Int
    public let totalTokens: Int64
    public let totalCostUSD: Decimal
    public let cacheHitRate: Double?
    public let cacheNetSavingsUSD: Decimal
    public let topModelName: String?
    public let costShare: Double
    public let longContextRequestCount: Int
    public let pricedRequestCount: Int
    public let unpricedRequestCount: Int

    public init(
        workspaceID: String,
        displayName: String,
        canonicalPath: String?,
        isUnassigned: Bool = false,
        sessionCount: Int,
        subagentCount: Int,
        requestCount: Int,
        totalTokens: Int64,
        totalCostUSD: Decimal,
        cacheHitRate: Double?,
        cacheNetSavingsUSD: Decimal,
        topModelName: String?,
        costShare: Double,
        longContextRequestCount: Int = 0,
        pricedRequestCount: Int = 0,
        unpricedRequestCount: Int = 0
    ) {
        self.workspaceID = workspaceID
        self.displayName = displayName
        self.canonicalPath = canonicalPath
        self.isUnassigned = isUnassigned
        self.sessionCount = sessionCount
        self.subagentCount = subagentCount
        self.requestCount = requestCount
        self.totalTokens = totalTokens
        self.totalCostUSD = totalCostUSD
        self.cacheHitRate = cacheHitRate
        self.cacheNetSavingsUSD = cacheNetSavingsUSD
        self.topModelName = topModelName
        self.costShare = costShare
        self.longContextRequestCount = max(0, longContextRequestCount)
        self.pricedRequestCount = max(0, pricedRequestCount)
        self.unpricedRequestCount = max(0, unpricedRequestCount)
    }
}

/// Granularity mode for the Usage × Cost scatter plot.
public enum UsageScatterGranularity: String, Sendable, Equatable, Hashable, Codable, CaseIterable, Identifiable {
    case session
    case request

    public var id: String { rawValue }
}

/// Deterministic statistical classification explaining why a scatter point is flagged as an outlier.
public enum UsageScatterOutlierReason: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case longContextSurcharge
    case lowCacheEfficiency
    case highBlendedRate
    case highAbsoluteCost
}

/// Single point in the Usage × Cost scatter / bubble plot (either a root session tree or a request).
public struct UsageScatterPoint: Sendable, Equatable, Hashable, Codable, Identifiable {
    public let id: String
    public let granularity: UsageScatterGranularity
    public let label: String
    public let subtitle: String?
    public let primaryModelFamilyID: String
    public let primaryModelName: String
    public let requestCount: Int
    public let totalTokens: Int64
    public let outputTokens: Int64
    public let totalPromptTokens: Int64
    public let totalCostUSD: Double
    public let blendedUSDPerMillionTokens: Double?
    public let cacheHitRate: Double?
    public let usedAboveThreshold: Bool
    public let isOutlier: Bool
    public let outlierReason: UsageScatterOutlierReason?
    public let timestamp: Date?
    public let conversationID: String
    public let stepIndex: Int?

    public init(
        id: String,
        granularity: UsageScatterGranularity,
        label: String,
        subtitle: String?,
        primaryModelFamilyID: String,
        primaryModelName: String,
        requestCount: Int = 1,
        totalTokens: Int64,
        outputTokens: Int64,
        totalPromptTokens: Int64,
        totalCostUSD: Double,
        blendedUSDPerMillionTokens: Double?,
        cacheHitRate: Double?,
        usedAboveThreshold: Bool,
        isOutlier: Bool,
        outlierReason: UsageScatterOutlierReason?,
        timestamp: Date?,
        conversationID: String,
        stepIndex: Int?
    ) {
        self.id = id
        self.granularity = granularity
        self.label = label
        self.subtitle = subtitle
        self.primaryModelFamilyID = primaryModelFamilyID
        self.primaryModelName = primaryModelName
        self.requestCount = max(1, requestCount)
        self.totalTokens = max(0, totalTokens)
        self.outputTokens = max(0, outputTokens)
        self.totalPromptTokens = max(0, totalPromptTokens)
        self.totalCostUSD = (totalCostUSD.isFinite && totalCostUSD >= 0) ? totalCostUSD : 0.0
        self.blendedUSDPerMillionTokens = blendedUSDPerMillionTokens.flatMap { ($0.isFinite && $0 >= 0) ? $0 : nil }
        self.cacheHitRate = cacheHitRate.flatMap { $0.isFinite ? min(max($0, 0.0), 1.0) : nil }
        self.usedAboveThreshold = usedAboveThreshold
        self.isOutlier = isOutlier
        self.outlierReason = outlierReason
        self.timestamp = timestamp
        self.conversationID = conversationID
        self.stepIndex = stepIndex
    }
}

/// Effort tier extracted from Antigravity model identifiers or picker labels.
/// Never fabricated: models without an explicit effort suffix/tag map to `.standard`.
public enum UsageEffortTier: String, Sendable, Equatable, Hashable, Codable, CaseIterable, Identifiable {
    case xhigh
    case high
    case medium
    case low
    case standard

    public var id: String { rawValue }

    internal var slotIndex: UInt8 {
        switch self {
        case .xhigh: return 0
        case .high: return 1
        case .medium: return 2
        case .low: return 3
        case .standard: return 4
        }
    }

    internal static func fromSlotIndex(_ index: UInt8) -> UsageEffortTier {
        switch index {
        case 0: return .xhigh
        case 1: return .high
        case 2: return .medium
        case 3: return .low
        default: return .standard
        }
    }
}

/// Aggregated usage & FinOps attribution summary for a single `UsageEffortTier`.
public struct UsageEffortSummary: Sendable, Equatable, Hashable, Codable, Identifiable {
    public var id: String { tier.rawValue }

    public let tier: UsageEffortTier
    public let requestCount: Int
    public let totalTokens: Int64
    public let inputTokens: Int64
    public let outputTokens: Int64
    public let thinkingTokens: Int64
    public let cacheReadTokens: Int64
    public let cacheWriteTokens: Int64
    public let estimatedCostUSD: Decimal
    public let cacheNetSavingsUSD: Decimal
    public let costShare: Double
    public let tokenShare: Double
    public let thinkingShareOfOutput: Double?
    public let longContextRequestCount: Int
    public let hasPricedTurns: Bool
    public let thinkingReportedRequestCount: Int

    public init(
        tier: UsageEffortTier,
        requestCount: Int,
        totalTokens: Int64,
        inputTokens: Int64,
        outputTokens: Int64,
        thinkingTokens: Int64,
        cacheReadTokens: Int64,
        cacheWriteTokens: Int64,
        estimatedCostUSD: Decimal,
        cacheNetSavingsUSD: Decimal,
        costShare: Double,
        tokenShare: Double,
        thinkingShareOfOutput: Double?,
        longContextRequestCount: Int,
        hasPricedTurns: Bool,
        thinkingReportedRequestCount: Int = 0
    ) {
        self.tier = tier
        self.requestCount = requestCount
        self.totalTokens = totalTokens
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.thinkingTokens = thinkingTokens
        self.cacheReadTokens = cacheReadTokens
        self.cacheWriteTokens = cacheWriteTokens
        self.estimatedCostUSD = estimatedCostUSD
        self.cacheNetSavingsUSD = cacheNetSavingsUSD
        self.costShare = costShare
        self.tokenShare = tokenShare
        self.thinkingShareOfOutput = thinkingShareOfOutput
        self.longContextRequestCount = longContextRequestCount
        self.hasPricedTurns = hasPricedTurns
        self.thinkingReportedRequestCount = max(0, thinkingReportedRequestCount)
    }
}

/// Aggregated usage & FinOps attribution summary for a single `UsageClientSurface`.
public struct UsageClientSurfaceSummary: Sendable, Equatable, Hashable, Codable, Identifiable {
    public var id: String { surface.rawValue }

    public let surface: UsageClientSurface
    public let requestCount: Int
    public let totalTokens: Int64
    public let inputTokens: Int64
    public let outputTokens: Int64
    public let thinkingTokens: Int64
    public let cacheReadTokens: Int64
    public let cacheWriteTokens: Int64
    public let estimatedCostUSD: Decimal
    public let cacheNetSavingsUSD: Decimal
    public let costShare: Double
    public let tokenShare: Double
    public let thinkingShareOfOutput: Double?
    public let longContextRequestCount: Int
    public let hasPricedTurns: Bool
    public let sessionCount: Int
    public let subagentCount: Int
    public let thinkingReportedRequestCount: Int
    public let pricedRequestCount: Int
    public let unpricedRequestCount: Int

    public init(
        surface: UsageClientSurface,
        requestCount: Int,
        totalTokens: Int64,
        inputTokens: Int64,
        outputTokens: Int64,
        thinkingTokens: Int64,
        cacheReadTokens: Int64,
        cacheWriteTokens: Int64,
        estimatedCostUSD: Decimal,
        cacheNetSavingsUSD: Decimal,
        costShare: Double,
        tokenShare: Double,
        thinkingShareOfOutput: Double?,
        longContextRequestCount: Int,
        hasPricedTurns: Bool,
        sessionCount: Int = 0,
        subagentCount: Int = 0,
        thinkingReportedRequestCount: Int = 0,
        pricedRequestCount: Int = 0,
        unpricedRequestCount: Int = 0
    ) {
        self.surface = surface
        self.requestCount = requestCount
        self.totalTokens = totalTokens
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.thinkingTokens = thinkingTokens
        self.cacheReadTokens = cacheReadTokens
        self.cacheWriteTokens = cacheWriteTokens
        self.estimatedCostUSD = estimatedCostUSD
        self.cacheNetSavingsUSD = cacheNetSavingsUSD
        self.costShare = costShare
        self.tokenShare = tokenShare
        self.thinkingShareOfOutput = thinkingShareOfOutput
        self.longContextRequestCount = longContextRequestCount
        self.hasPricedTurns = hasPricedTurns
        self.sessionCount = max(0, sessionCount)
        self.subagentCount = max(0, subagentCount)
        self.thinkingReportedRequestCount = max(0, thinkingReportedRequestCount)
        self.pricedRequestCount = max(0, pricedRequestCount)
        self.unpricedRequestCount = max(0, unpricedRequestCount)
    }
}

/// Explicit total cell state for both 7×24 activity matrix and 13-week calendar heatmaps.
public enum UsageHeatmapCellState: Sendable, Equatable, Hashable, Codable {
    case outsideWindow
    case empty
    case active(intensityBucket: Int)
}

/// Single weekday × hour bucket (`weekdayIndex: 0 = Mon ... 6 = Sun`, `hour: 0...23`).
public struct UsageWeekdayHourCell: Sendable, Equatable, Hashable, Codable, Identifiable {
    public let id: String
    public let weekdayIndex: Int
    public let hour: Int
    public let requestCount: Int
    public let totalTokens: Int64
    public let estimatedCostUSD: Decimal
    public let state: UsageHeatmapCellState
    public let pricedRequestCount: Int
    public let unpricedRequestCount: Int
    public let costIntensityBucket: Int
    public let inSelectedWindow: Bool

    public init(
        weekdayIndex: Int,
        hour: Int,
        requestCount: Int,
        totalTokens: Int64,
        estimatedCostUSD: Decimal,
        state: UsageHeatmapCellState,
        pricedRequestCount: Int = 0,
        unpricedRequestCount: Int = 0,
        costIntensityBucket: Int = 0,
        inSelectedWindow: Bool = true
    ) {
        self.id = Self.cachedID(weekdayIndex: weekdayIndex, hour: hour)
        self.weekdayIndex = weekdayIndex
        self.hour = hour
        self.requestCount = requestCount
        self.totalTokens = totalTokens
        self.estimatedCostUSD = estimatedCostUSD
        self.state = state
        self.pricedRequestCount = max(0, pricedRequestCount)
        self.unpricedRequestCount = max(0, unpricedRequestCount)
        self.costIntensityBucket = min(max(0, costIntensityBucket), 4)
        self.inSelectedWindow = inSelectedWindow
    }

    private static let precomputedIDs: [String] = {
        var ids: [String] = []
        ids.reserveCapacity(168)
        for wd in 0..<7 {
            for hr in 0..<24 {
                ids.append("w\(wd)-h\(hr)")
            }
        }
        return ids
    }()

    @inline(__always)
    private static func cachedID(weekdayIndex: Int, hour: Int) -> String {
        if weekdayIndex >= 0 && weekdayIndex < 7 && hour >= 0 && hour < 24 {
            return precomputedIDs[weekdayIndex * 24 + hour]
        }
        return "w\(weekdayIndex)-h\(hour)"
    }

    public var isUnpricedOnly: Bool {
        unpricedRequestCount > 0 && pricedRequestCount == 0
    }

    public var hasUnpricedTurns: Bool {
        unpricedRequestCount > 0
    }

    public var pricingCoverage: UsagePricingCoverageState {
        UsagePricingCoverageState.derive(pricedCount: pricedRequestCount, unpricedCount: unpricedRequestCount)
    }

    public func intensityBucket(for metric: UsageHeatmapMetric) -> Int {
        switch metric {
        case .tokens:
            if case .active(let bucket) = state { return bucket }
            return 0
        case .cost:
            guard pricedRequestCount > 0 else { return 0 }
            return costIntensityBucket
        }
    }
}

/// Single weekday × 2-hour-pair bucket (`weekdayIndex: 0 = Mon ... 6 = Sun`, `hourPairStart: 0, 2, ..., 22`).
public struct UsageWeekdayHourPairCell: Sendable, Equatable, Hashable, Codable, Identifiable {
    public let id: String
    public let weekdayIndex: Int
    public let hourPairStart: Int
    public let requestCount: Int
    public let pricedRequestCount: Int
    public let unpricedRequestCount: Int
    public let totalTokens: Int64
    public let estimatedCostUSD: Decimal
    public let state: UsageHeatmapCellState
    public let costIntensityBucket: Int
    public let inSelectedWindow: Bool

    public init(
        weekdayIndex: Int,
        hourPairStart: Int,
        requestCount: Int,
        pricedRequestCount: Int = 0,
        unpricedRequestCount: Int = 0,
        totalTokens: Int64,
        estimatedCostUSD: Decimal,
        state: UsageHeatmapCellState,
        costIntensityBucket: Int = 0,
        inSelectedWindow: Bool = true
    ) {
        self.id = Self.cachedID(weekdayIndex: weekdayIndex, hourPairStart: hourPairStart)
        self.weekdayIndex = weekdayIndex
        self.hourPairStart = hourPairStart
        self.requestCount = max(0, requestCount)
        self.pricedRequestCount = max(0, pricedRequestCount)
        self.unpricedRequestCount = max(0, unpricedRequestCount)
        self.totalTokens = max(0, totalTokens)
        self.estimatedCostUSD = estimatedCostUSD
        self.state = state
        self.costIntensityBucket = min(max(0, costIntensityBucket), 4)
        self.inSelectedWindow = inSelectedWindow
    }

    private init(copying base: UsageWeekdayHourPairCell, inSelectedWindow: Bool) {
        self.id = base.id
        self.weekdayIndex = base.weekdayIndex
        self.hourPairStart = base.hourPairStart
        self.requestCount = base.requestCount
        self.pricedRequestCount = base.pricedRequestCount
        self.unpricedRequestCount = base.unpricedRequestCount
        self.totalTokens = base.totalTokens
        self.estimatedCostUSD = base.estimatedCostUSD
        self.state = base.state
        self.costIntensityBucket = base.costIntensityBucket
        self.inSelectedWindow = inSelectedWindow
    }

    internal func withInSelectedWindow(_ flag: Bool) -> UsageWeekdayHourPairCell {
        inSelectedWindow == flag ? self : UsageWeekdayHourPairCell(copying: self, inSelectedWindow: flag)
    }

    private static let precomputedIDs: [String] = {
        var ids: [String] = []
        ids.reserveCapacity(84)
        for wd in 0..<7 {
            for pair in 0..<12 {
                ids.append("w\(wd)-hp\(pair * 2)")
            }
        }
        return ids
    }()

    @inline(__always)
    private static func cachedID(weekdayIndex: Int, hourPairStart: Int) -> String {
        if weekdayIndex >= 0 && weekdayIndex < 7 && hourPairStart >= 0 && hourPairStart < 24 && (hourPairStart & 1) == 0 {
            return precomputedIDs[weekdayIndex * 12 + (hourPairStart >> 1)]
        }
        return "w\(weekdayIndex)-hp\(hourPairStart)"
    }

    public var isUnpricedOnly: Bool {
        unpricedRequestCount > 0 && pricedRequestCount == 0
    }

    public var hasUnpricedTurns: Bool {
        unpricedRequestCount > 0
    }

    public var pricingCoverage: UsagePricingCoverageState {
        UsagePricingCoverageState.derive(pricedCount: pricedRequestCount, unpricedCount: unpricedRequestCount)
    }

    public var drillFilter: UsageHeatmapDrillFilter {
        .weekdayHourPair(weekday: weekdayIndex, hourPairStart: hourPairStart)
    }

    public func intensityBucket(for metric: UsageHeatmapMetric) -> Int {
        switch metric {
        case .tokens:
            if case .active(let bucket) = state { return bucket }
            return 0
        case .cost:
            guard pricedRequestCount > 0 else { return 0 }
            return costIntensityBucket
        }
    }
}

/// Complete 7×24 (168-cell) weekday × local-hour activity matrix snapshot.
public struct UsageActivityMatrixSnapshot: Sendable, Equatable, Hashable, Codable {
    public let cells: [UsageWeekdayHourCell]
    public let peakCellID: String?
    public let maxCellTokens: Int64
    public let activeCellCount: Int
    public let timestampedTurnCount: Int

    public init(
        cells: [UsageWeekdayHourCell],
        peakCellID: String?,
        maxCellTokens: Int64,
        activeCellCount: Int,
        timestampedTurnCount: Int
    ) {
        self.cells = cells
        self.peakCellID = peakCellID
        self.maxCellTokens = maxCellTokens
        self.activeCellCount = activeCellCount
        self.timestampedTurnCount = timestampedTurnCount
    }

    public static let empty: UsageActivityMatrixSnapshot = {
        var cells: [UsageWeekdayHourCell] = []
        cells.reserveCapacity(168)
        for weekday in 0..<7 {
            for hour in 0..<24 {
                cells.append(
                    UsageWeekdayHourCell(
                        weekdayIndex: weekday,
                        hour: hour,
                        requestCount: 0,
                        totalTokens: 0,
                        estimatedCostUSD: 0,
                        state: .empty
                    )
                )
            }
        }
        return UsageActivityMatrixSnapshot(
            cells: cells,
            peakCellID: nil,
            maxCellTokens: 0,
            activeCellCount: 0,
            timestampedTurnCount: 0
        )
    }()
}

/// Single day cell inside the 24-week (168-day) or 12-week (84-day) Monday-to-Sunday calendar heatmap.
public struct UsageCalendarDayCell: Sendable, Equatable, Hashable, Codable, Identifiable {
    public let id: String
    public let dayStart: Date
    public let weekIndex: Int
    public let weekdayIndex: Int
    public let requestCount: Int
    public let totalTokens: Int64
    public let estimatedCostUSD: Decimal
    public let state: UsageHeatmapCellState
    public let pricedRequestCount: Int
    public let unpricedRequestCount: Int
    public let costIntensityBucket: Int
    public let inSelectedWindow: Bool

    public init(
        id: String,
        dayStart: Date,
        weekIndex: Int,
        weekdayIndex: Int,
        requestCount: Int,
        totalTokens: Int64,
        estimatedCostUSD: Decimal,
        state: UsageHeatmapCellState,
        pricedRequestCount: Int = 0,
        unpricedRequestCount: Int = 0,
        costIntensityBucket: Int = 0,
        inSelectedWindow: Bool = true
    ) {
        self.id = id
        self.dayStart = dayStart
        self.weekIndex = weekIndex
        self.weekdayIndex = weekdayIndex
        self.requestCount = requestCount
        self.totalTokens = totalTokens
        self.estimatedCostUSD = estimatedCostUSD
        self.state = state
        self.pricedRequestCount = max(0, pricedRequestCount)
        self.unpricedRequestCount = max(0, unpricedRequestCount)
        self.costIntensityBucket = min(max(0, costIntensityBucket), 4)
        self.inSelectedWindow = inSelectedWindow
    }

    private init(copying base: UsageCalendarDayCell, inSelectedWindow: Bool) {
        self.id = base.id
        self.dayStart = base.dayStart
        self.weekIndex = base.weekIndex
        self.weekdayIndex = base.weekdayIndex
        self.requestCount = base.requestCount
        self.totalTokens = base.totalTokens
        self.estimatedCostUSD = base.estimatedCostUSD
        self.state = base.state
        self.pricedRequestCount = base.pricedRequestCount
        self.unpricedRequestCount = base.unpricedRequestCount
        self.costIntensityBucket = base.costIntensityBucket
        self.inSelectedWindow = inSelectedWindow
    }

    internal func withInSelectedWindow(_ flag: Bool) -> UsageCalendarDayCell {
        inSelectedWindow == flag ? self : UsageCalendarDayCell(copying: self, inSelectedWindow: flag)
    }

    public var isUnpricedOnly: Bool {
        unpricedRequestCount > 0 && pricedRequestCount == 0
    }

    public var hasUnpricedTurns: Bool {
        unpricedRequestCount > 0
    }

    public var pricingCoverage: UsagePricingCoverageState {
        UsagePricingCoverageState.derive(pricedCount: pricedRequestCount, unpricedCount: unpricedRequestCount)
    }

    public var drillFilter: UsageHeatmapDrillFilter {
        .calendarDay(dayKey: id)
    }

    public func intensityBucket(for metric: UsageHeatmapMetric) -> Int {
        switch metric {
        case .tokens:
            if case .active(let bucket) = state { return bucket }
            return 0
        case .cost:
            guard pricedRequestCount > 0 else { return 0 }
            return costIntensityBucket
        }
    }
}

/// Complete 24-week (168-day, 24 cols × 7 rows) Monday-anchored calendar heatmap snapshot.
public struct UsageCalendarHeatmapSnapshot: Sendable, Equatable, Hashable, Codable {
    public static let weekCount: Int = 24
    public static let cellCount: Int = 168

    public let cells: [UsageCalendarDayCell]
    public let activeDayCount: Int
    public let currentStreakDays: Int
    public let longestStreakDays: Int
    public let peakDayID: String?
    public let maxDayTokens: Int64
    public let windowStartDate: Date?
    /// Exact local civil date (`yyyy-MM-dd`) of the snapshot's `referenceNow` (never a padded future Sunday).
    public let referenceDayID: String?

    public init(
        cells: [UsageCalendarDayCell],
        activeDayCount: Int,
        currentStreakDays: Int,
        longestStreakDays: Int,
        peakDayID: String?,
        maxDayTokens: Int64,
        windowStartDate: Date?,
        referenceDayID: String? = nil
    ) {
        self.cells = cells
        self.activeDayCount = activeDayCount
        self.currentStreakDays = currentStreakDays
        self.longestStreakDays = longestStreakDays
        self.peakDayID = peakDayID
        self.maxDayTokens = maxDayTokens
        self.windowStartDate = windowStartDate
        self.referenceDayID = referenceDayID
    }

    public static func empty(
        referenceNow: Date = Date(timeIntervalSince1970: 0),
        calendar: Calendar = .current
    ) -> UsageCalendarHeatmapSnapshot {
        UsageAggregator.buildEmptyCalendarHeatmap(referenceNow: referenceNow, calendar: calendar)
    }

    public static let empty: UsageCalendarHeatmapSnapshot = {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        return UsageAggregator.buildEmptyCalendarHeatmap(
            referenceNow: Date(timeIntervalSince1970: 0),
            calendar: utc
        )
    }()
}

/// Full-history Activity Rhythm snapshot (C3 Scheme A & B4):
/// Always reads the full historical index for 7×12 2-hour weekday matrix + 12-week (84-day) calendar,
/// marking `inSelectedWindow` per cell while keeping all historical active cells clickable for drill-down.
public struct UsageHistoricalRhythmSnapshot: Sendable, Equatable, Hashable, Codable {
    public static let calendarWeekCount: Int = 12
    public static let calendarCellCount: Int = 84
    public static let pairMatrixCellCount: Int = 84

    public let weekdayHourPairs: [UsageWeekdayHourPairCell]
    public let calendar12Weeks: [UsageCalendarDayCell]
    public let activeDayCount12Weeks: Int
    public let currentStreakDays: Int
    public let longestStreakDays: Int
    public let peakDayID12Weeks: String?
    public let maxDayTokens12Weeks: Int64
    public let maxDayCostUSD12Weeks: Decimal
    public let peakPairID: String?
    public let maxPairTokens: Int64
    public let maxPairCostUSD: Decimal
    public let timestampedTurnCount: Int
    public let referenceDayID: String?

    public init(
        weekdayHourPairs: [UsageWeekdayHourPairCell],
        calendar12Weeks: [UsageCalendarDayCell],
        activeDayCount12Weeks: Int,
        currentStreakDays: Int,
        longestStreakDays: Int,
        peakDayID12Weeks: String?,
        maxDayTokens12Weeks: Int64,
        maxDayCostUSD12Weeks: Decimal,
        peakPairID: String?,
        maxPairTokens: Int64,
        maxPairCostUSD: Decimal,
        timestampedTurnCount: Int,
        referenceDayID: String?
    ) {
        self.weekdayHourPairs = weekdayHourPairs
        self.calendar12Weeks = calendar12Weeks
        self.activeDayCount12Weeks = activeDayCount12Weeks
        self.currentStreakDays = currentStreakDays
        self.longestStreakDays = longestStreakDays
        self.peakDayID12Weeks = peakDayID12Weeks
        self.maxDayTokens12Weeks = maxDayTokens12Weeks
        self.maxDayCostUSD12Weeks = maxDayCostUSD12Weeks
        self.peakPairID = peakPairID
        self.maxPairTokens = maxPairTokens
        self.maxPairCostUSD = maxPairCostUSD
        self.timestampedTurnCount = timestampedTurnCount
        self.referenceDayID = referenceDayID
    }

    public static let empty: UsageHistoricalRhythmSnapshot = {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        return UsageAggregator.buildEmptyHistoricalRhythm(
            referenceNow: Date(timeIntervalSince1970: 0),
            calendar: utc
        )
    }()
}

/// Pace classification of current 5-hour burn relative to calibrated local historical P90.
public enum UsageBurnPaceTier: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case calm
    case elevated
    case surge
}

/// Fail-closed historical calibration state for the passive rolling 5-hour burn rate.
public enum UsageBurnRateBaseline: Sendable, Equatable, Hashable, Codable {
    case insufficientHistory(observedWindows: Int)
    case calibrated(p90Tokens: Int64, peakTokens: Int64, ratioToP90: Double, paceTier: UsageBurnPaceTier)
}

/// Explicit total state of local-only passive rolling 5-hour burn telemetry (never fabricates server quota caps).
public enum UsageBurnRateState: Sendable, Equatable, Hashable, Codable {
    case unavailable
    case quiet(historicalP90Tokens: Int64?, historicalWindowCount: Int)
    case active(
        windowTokens: Int64,
        windowCostUSD: Decimal,
        requestCount: Int,
        tokensPerHour: Int64,
        costPerHourUSD: Decimal,
        baseline: UsageBurnRateBaseline
    )
}

/// Companion cost-isolation and P90-cost calibration telemetry for the rolling 5-hour burn pill (C4 & B5).
///
/// Strictly enforces:
/// - Historical `p90CostUSD` only collects disjoint 5-hour blocks that are 100% priced (`pricedRequestCount > 0 && unpricedRequestCount == 0`)
///   and requires `>= UsageDiagnosticThresholds.minHistoricalBlocksForP90` (3) blocks.
/// - Current 5-hour window with `pricedRequestCount == 0` exposes `windowCostUSD == nil` (no false `$0.00`).
/// - Current 5-hour window with any `unpricedRequestCount > 0` fails closed (`ratioToP90Cost == nil`, `isAboveP90Cost == false`).
public struct UsageBurnRateDetail: Sendable, Equatable, Hashable, Codable {
    public let pricedRequestCount: Int
    public let unpricedRequestCount: Int
    public let windowCostUSD: Decimal?
    public let costPerHourUSD: Decimal?
    public let historicalFullyPricedWindowCount: Int
    public let p90CostUSD: Double?
    public let peakCostUSD: Double?
    public let ratioToP90Cost: Double?
    public let isAboveP90Cost: Bool

    public init(
        pricedRequestCount: Int = 0,
        unpricedRequestCount: Int = 0,
        windowCostUSD: Decimal? = nil,
        costPerHourUSD: Decimal? = nil,
        historicalFullyPricedWindowCount: Int = 0,
        p90CostUSD: Double? = nil,
        peakCostUSD: Double? = nil,
        ratioToP90Cost: Double? = nil,
        isAboveP90Cost: Bool = false
    ) {
        self.pricedRequestCount = max(0, pricedRequestCount)
        self.unpricedRequestCount = max(0, unpricedRequestCount)
        self.windowCostUSD = windowCostUSD
        self.costPerHourUSD = costPerHourUSD
        self.historicalFullyPricedWindowCount = max(0, historicalFullyPricedWindowCount)
        self.p90CostUSD = p90CostUSD.flatMap { ($0.isFinite && $0 >= 0) ? $0 : nil }
        self.peakCostUSD = peakCostUSD.flatMap { ($0.isFinite && $0 >= 0) ? $0 : nil }
        let failClosed = unpricedRequestCount > 0 || self.p90CostUSD == nil
        self.ratioToP90Cost = failClosed ? nil : ratioToP90Cost.flatMap { ($0.isFinite && $0 >= 0) ? $0 : nil }
        self.isAboveP90Cost = failClosed ? false : isAboveP90Cost
    }

    public static let unavailable = UsageBurnRateDetail()

    public var pricingCoverage: UsagePricingCoverageState {
        UsagePricingCoverageState.derive(pricedCount: pricedRequestCount, unpricedCount: unpricedRequestCount)
    }

    public var isCompletelyUnpriced: Bool {
        pricedRequestCount == 0 && unpricedRequestCount > 0
    }

    public var hasAnyUnpricedTurns: Bool {
        unpricedRequestCount > 0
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
    public let finOps: UsageFinOpsSummary
    public let costAnatomy: UsageCostAnatomy
    public let sessionTrees: [UsageSessionTreeSummary]
    public let workspaces: [UsageWorkspaceSummary]
    public let sessionScatterPoints: [UsageScatterPoint]
    public let effortTiers: [UsageEffortSummary]
    public let clientSurfaces: [UsageClientSurfaceSummary]
    public let activityMatrix: UsageActivityMatrixSnapshot
    public let calendarHeatmap: UsageCalendarHeatmapSnapshot
    public let historicalRhythm: UsageHistoricalRhythmSnapshot
    public let rolling5hBurnRate: UsageBurnRateState
    public let rolling5hBurnRateDetail: UsageBurnRateDetail
    /// Explicit availability state of read-only `conversation_summaries.db` metadata.
    public let metadataAvailability: UsageMetadataAvailability

    /// Pure derived convenience property backed strictly by `metadataAvailability`.
    public var hasConversationMetadata: Bool {
        metadataAvailability.isAvailable
    }

    /// Explicit fail-closed pricing coverage state derived strictly from priced/unpriced request counts.
    public var pricingCoverage: UsagePricingCoverageState {
        UsagePricingCoverageState.derive(pricedCount: pricedRequests, unpricedCount: unpricedRequests)
    }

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
        requests: [UsageRequestRecord] = [],
        finOps: UsageFinOpsSummary = .empty,
        costAnatomy: UsageCostAnatomy = .zero,
        sessionTrees: [UsageSessionTreeSummary] = [],
        workspaces: [UsageWorkspaceSummary] = [],
        sessionScatterPoints: [UsageScatterPoint] = [],
        effortTiers: [UsageEffortSummary] = [],
        clientSurfaces: [UsageClientSurfaceSummary] = [],
        activityMatrix: UsageActivityMatrixSnapshot = .empty,
        calendarHeatmap: UsageCalendarHeatmapSnapshot = .empty,
        historicalRhythm: UsageHistoricalRhythmSnapshot = .empty,
        rolling5hBurnRate: UsageBurnRateState = .unavailable,
        rolling5hBurnRateDetail: UsageBurnRateDetail = .unavailable,
        metadataAvailability: UsageMetadataAvailability? = nil,
        hasConversationMetadata: Bool = false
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
        self.finOps = finOps
        self.costAnatomy = costAnatomy
        self.sessionTrees = sessionTrees
        self.workspaces = workspaces
        self.sessionScatterPoints = sessionScatterPoints
        self.effortTiers = effortTiers
        self.clientSurfaces = clientSurfaces
        self.activityMatrix = activityMatrix
        self.calendarHeatmap = calendarHeatmap
        self.historicalRhythm = historicalRhythm
        self.rolling5hBurnRate = rolling5hBurnRate
        self.rolling5hBurnRateDetail = rolling5hBurnRateDetail
        if let metadataAvailability {
            self.metadataAvailability = metadataAvailability
        } else if hasConversationMetadata {
            self.metadataAvailability = .available(summaryCount: max(1, sessionTrees.count))
        } else {
            self.metadataAvailability = .unavailable
        }
    }

    /// Resolves a focused trend bucket ID (`hourKey` or `dayKey`) to an exact `DateInterval` (C6).
    public func bucketFocus(
        forBucketID bucketID: String,
        isHourly: Bool,
        calendar: Calendar = .current
    ) -> UsageTrendBucketFocus? {
        if isHourly {
            guard let bucket = hourlyBuckets.first(where: { $0.hourKey == bucketID }) else { return nil }
            return UsageTrendBucketFocus(
                bucketID: bucketID,
                interval: bucket.focusInterval(calendar: calendar),
                isHourly: true
            )
        } else {
            guard let bucket = dailyBuckets.first(where: { $0.dayKey == bucketID }) else { return nil }
            return UsageTrendBucketFocus(
                bucketID: bucketID,
                interval: bucket.focusInterval(calendar: calendar),
                isHourly: false
            )
        }
    }

    /// Returns session trees that have at least one step falling inside `interval` (`stepTrajectory` check, C6).
    public func sessionTrees(overlappingBucketInterval interval: DateInterval) -> [UsageSessionTreeSummary] {
        UsageAggregator.filterSessionTrees(sessionTrees, focusedBucketInterval: interval)
    }

    /// Returns session scatter points belonging to sessions active inside `interval` (C6).
    public func sessionScatterPoints(overlappingBucketInterval interval: DateInterval) -> [UsageScatterPoint] {
        UsageAggregator.filterSessionScatterPoints(
            sessionScatterPoints,
            sessions: sessionTrees,
            focusedBucketInterval: interval
        )
    }

    /// Returns scatter plot points for the requested granularity.
    /// `.session` returns precomputed `sessionScatterPoints` in O(1); `.request` builds points on demand
    /// from `requests` enriched with session titles and workspaces from `sessionTrees`.
    public func scatterPoints(
        granularity: UsageScatterGranularity,
        limit: Int? = nil
    ) -> [UsageScatterPoint] {
        switch granularity {
        case .session:
            if let limit, limit > 0, sessionScatterPoints.count > limit {
                return UsageAggregator.downsampleScatterPoints(sessionScatterPoints, limit: limit)
            }
            return sessionScatterPoints
        case .request:
            return UsageAggregator.buildRequestScatterPoints(
                from: requests,
                sessionTrees: sessionTrees,
                limit: limit
            )
        }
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
        generatedAt: Date = Date(timeIntervalSince1970: 0),
        calendar: Calendar = .current,
        rolling5hBurnRate: UsageBurnRateState = .unavailable,
        rolling5hBurnRateDetail: UsageBurnRateDetail = .unavailable,
        historicalRhythm: UsageHistoricalRhythmSnapshot? = nil,
        metadataAvailability: UsageMetadataAvailability? = nil,
        hasConversationMetadata: Bool = false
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
            dailyBuckets: [],
            costAnatomy: .zero,
            effortTiers: [],
            clientSurfaces: [],
            activityMatrix: .empty,
            calendarHeatmap: UsageCalendarHeatmapSnapshot.empty(referenceNow: generatedAt, calendar: calendar),
            historicalRhythm: historicalRhythm ?? UsageAggregator.buildEmptyHistoricalRhythm(referenceNow: generatedAt, calendar: calendar),
            rolling5hBurnRate: rolling5hBurnRate,
            rolling5hBurnRateDetail: rolling5hBurnRateDetail,
            metadataAvailability: metadataAvailability,
            hasConversationMetadata: hasConversationMetadata
        )
    }

    /// Deterministic offline sample snapshot for `--gui-smoke` and `SnapshotRenderer` (zero disk/network IO).
    /// Includes 3 projects (`Himalaya`, `ColabFleet`, `ShaderLab`), a 4-worker Swarm session tree with
    /// temporary worktrees rolled into `Himalaya`, a `>200K` long-context surcharge outlier, and multi-model turns.
    public static var smokeSample: UsageAggregateSnapshot {
        // Fixed deterministic Sunday reference timestamp: 2026-11-29T12:00:00Z
        // Aligns dailyBuckets (11-23..11-29), 24-week calendarHeatmap end (11-29), activityMatrix,
        // rolling5hBurnRate, and historical pre-2026-12-01 rateSchedule turns onto ONE anchor date.
        let anchor = Date(timeIntervalSince1970: 1_795_953_600)
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt

        let metadata: [String: UsageConversationMetadata] = [
            "smoke-swarm-root": UsageConversationMetadata(
                conversationID: "smoke-swarm-root",
                title: "Usage FinOps & Scatter Plot Prototype",
                workspaceURI: "file:///workspace/Projects/Himalaya",
                parentConversationID: nil,
                nestingDepth: 0,
                agentName: nil,
                clientSurface: .antigravity
            ),
            "smoke-swarm-core": UsageConversationMetadata(
                conversationID: "smoke-swarm-core",
                title: "Core FinOps & Session Tree Engine",
                workspaceURI: "file:///workspace/.gemini/antigravity/worktrees/smoke-swarm-root/swarm-core-infra-dev",
                parentConversationID: "smoke-swarm-root",
                nestingDepth: 1,
                agentName: "core-infra-dev",
                clientSurface: .antigravity
            ),
            "smoke-swarm-design": UsageConversationMetadata(
                conversationID: "smoke-swarm-design",
                title: "Spatial Design & Motion Spec",
                workspaceURI: "file:///workspace/.gemini/antigravity/worktrees/smoke-swarm-root/swarm-design-advisor",
                parentConversationID: "smoke-swarm-root",
                nestingDepth: 1,
                agentName: "design-advisor",
                clientSurface: .antigravity
            ),
            "smoke-swarm-ui": UsageConversationMetadata(
                conversationID: "smoke-swarm-ui",
                title: "SwiftUI Scatter & Tree Inspector",
                workspaceURI: "file:///workspace/.gemini/antigravity/worktrees/smoke-swarm-root/swarm-ui-builder",
                parentConversationID: "smoke-swarm-root",
                nestingDepth: 1,
                agentName: "ui-builder",
                clientSurface: .antigravity
            ),
            "smoke-swarm-verify": UsageConversationMetadata(
                conversationID: "smoke-swarm-verify",
                title: "Property Tests & DisplayLink Audit",
                workspaceURI: "file:///workspace/.gemini/antigravity/worktrees/smoke-swarm-root/swarm-verifier",
                parentConversationID: "smoke-swarm-root",
                nestingDepth: 1,
                agentName: "verifier",
                clientSurface: .antigravity
            ),
            "smoke-conv-1": UsageConversationMetadata(
                conversationID: "smoke-conv-1",
                title: "Proxy Tunnel Zero-Drop Handshake",
                workspaceURI: "file:///workspace/Projects/Himalaya",
                parentConversationID: nil,
                nestingDepth: 0,
                agentName: nil,
                clientSurface: .antigravity
            ),
            "smoke-conv-2": UsageConversationMetadata(
                conversationID: "smoke-conv-2",
                title: "ColabFleet Multi-Node Scheduler Audit",
                workspaceURI: "file:///workspace/Projects/ColabFleet",
                parentConversationID: nil,
                nestingDepth: 0,
                agentName: nil,
                clientSurface: .antigravityCLI
            ),
            "smoke-conv-2-sub": UsageConversationMetadata(
                conversationID: "smoke-conv-2-sub",
                title: "Worker Lease Stress Probe",
                workspaceURI: "file:///workspace/.gemini/antigravity-cli/worktrees/smoke-conv-2/swarm-probe",
                parentConversationID: "smoke-conv-2",
                nestingDepth: 1,
                agentName: "lease-auditor",
                clientSurface: .antigravityCLI
            ),
            "smoke-conv-3": UsageConversationMetadata(
                conversationID: "smoke-conv-3",
                title: "Metal PBR Path Tracer Kernel",
                workspaceURI: "file:///workspace/Projects/ShaderLab",
                parentConversationID: nil,
                nestingDepth: 0,
                agentName: nil,
                clientSurface: .antigravityIDE
            ),
            "smoke-conv-outlier": UsageConversationMetadata(
                conversationID: "smoke-conv-outlier",
                title: "Full-Repo Monolith Context Dump (>200K)",
                workspaceURI: "file:///workspace/Projects/ColabFleet",
                parentConversationID: nil,
                nestingDepth: 0,
                agentName: nil,
                clientSurface: .antigravityCLI
            )
        ]

        let turns: [RawUsageTurn] = [
            // Day -6 (2026-11-25): Himalaya — Gemini 4 Argon (pre-doubling historical rateSchedule)
            RawUsageTurn(
                conversationID: "smoke-conv-1",
                stepIndex: 1,
                timestamp: anchor.addingTimeInterval(-6 * 86_400 + 2 * 3_600),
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
                hasExplicitCacheFields: true,
                clientSurface: .antigravity
            ),
            // Day -5 (2026-11-26): Himalaya — Gemini 4 Carbon (pre-doubling historical rateSchedule)
            RawUsageTurn(
                conversationID: "smoke-conv-1",
                stepIndex: 2,
                timestamp: anchor.addingTimeInterval(-5 * 86_400 - 3 * 3_600),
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
                hasExplicitCacheFields: true,
                clientSurface: .antigravity
            ),
            // Day -4 (2026-11-27): ColabFleet — Claude Opus 4.6 + subagent
            RawUsageTurn(
                conversationID: "smoke-conv-2",
                stepIndex: 1,
                timestamp: anchor.addingTimeInterval(-4 * 86_400 + 4 * 3_600),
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
                hasExplicitCacheFields: true,
                clientSurface: .antigravityCLI
            ),
            RawUsageTurn(
                conversationID: "smoke-conv-2-sub",
                stepIndex: 1,
                timestamp: anchor.addingTimeInterval(-4 * 86_400 + 4 * 3_600 + 480),
                rawModelID: "claude-sonnet-4-6",
                displayLabel: "Claude Sonnet 4.6",
                inputTokens: 16_000,
                outputTokens: 1_900,
                thinkingTokens: 700,
                cacheReadTokens: 98_000,
                cacheWriteTokens: 12_000,
                ttftMs: 1_380,
                streamingMs: 17_400,
                hasNativeTiming: true,
                hasExplicitCacheFields: true,
                clientSurface: .antigravityCLI
            ),
            // Day -3 (2026-11-28): ColabFleet — follow-up
            RawUsageTurn(
                conversationID: "smoke-conv-2",
                stepIndex: 2,
                timestamp: anchor.addingTimeInterval(-3 * 86_400 - 1 * 3_600),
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
                hasExplicitCacheFields: true,
                clientSurface: .antigravityCLI
            ),
            // Day -2 (2026-11-29): ShaderLab — Gemini 4 Hydrogen fast turns (Medium + Low effort)
            RawUsageTurn(
                conversationID: "smoke-conv-3",
                stepIndex: 1,
                timestamp: anchor.addingTimeInterval(-2 * 86_400 + 7 * 3_600),
                rawModelID: "gemini-4-hydrogen-tiered-medium",
                displayLabel: "Gemini 4 Hydrogen (Medium)",
                inputTokens: 38_000,
                outputTokens: 2_400,
                thinkingTokens: 800,
                cacheReadTokens: 195_000,
                cacheWriteTokens: 0,
                ttftMs: 780,
                streamingMs: 12_400,
                hasNativeTiming: true,
                hasExplicitCacheFields: true,
                clientSurface: .antigravityIDE
            ),
            RawUsageTurn(
                conversationID: "smoke-conv-3",
                stepIndex: 2,
                timestamp: anchor.addingTimeInterval(-2 * 86_400 + 7 * 3_600 + 1_200),
                rawModelID: "gemini-4-hydrogen-tiered-low",
                displayLabel: "Gemini 4 Hydrogen (Low)",
                inputTokens: 24_000,
                outputTokens: 3_100,
                thinkingTokens: 1_050,
                cacheReadTokens: 240_000,
                cacheWriteTokens: 0,
                ttftMs: 710,
                streamingMs: 14_800,
                hasNativeTiming: true,
                hasExplicitCacheFields: true,
                clientSurface: .antigravityIDE
            ),
            // Day -1 (2026-11-30): ColabFleet — >200K Long-Context Outlier (Claude Sonnet 4.5 aboveThreshold)
            RawUsageTurn(
                conversationID: "smoke-conv-outlier",
                stepIndex: 1,
                timestamp: anchor.addingTimeInterval(-1 * 86_400 + 3 * 3_600),
                rawModelID: "claude-sonnet-4-5",
                displayLabel: "Claude Sonnet 4.5",
                inputTokens: 148_000,
                outputTokens: 5_400,
                thinkingTokens: 2_600,
                cacheReadTokens: 72_000,
                cacheWriteTokens: 45_000,
                ttftMs: 3_420,
                streamingMs: 41_000,
                hasNativeTiming: true,
                hasExplicitCacheFields: true,
                clientSurface: .antigravityCLI
            ),
            RawUsageTurn(
                conversationID: "smoke-conv-outlier",
                stepIndex: 2,
                timestamp: anchor.addingTimeInterval(-1 * 86_400 + 3 * 3_600 + 600),
                rawModelID: "gemini-3.1-pro-preview",
                displayLabel: "Gemini 3.1 Pro",
                inputTokens: 125_000,
                outputTokens: 4_100,
                thinkingTokens: 1_900,
                cacheReadTokens: 110_000,
                cacheWriteTokens: 0,
                ttftMs: 2_890,
                streamingMs: 32_500,
                hasNativeTiming: true,
                hasExplicitCacheFields: true,
                clientSurface: .antigravityCLI
            ),
            // Day 0 (2026-12-01): Himalaya — Swarm Session Tree (root + 4 named subagents)
            RawUsageTurn(
                conversationID: "smoke-swarm-root",
                stepIndex: 1,
                timestamp: anchor.addingTimeInterval(-7_200),
                rawModelID: "gemini-4-neon-xhigh",
                displayLabel: "Gemini 4 Neon (XHigh)",
                inputTokens: 28_000,
                outputTokens: 2_900,
                thinkingTokens: 1_300,
                cacheReadTokens: 110_000,
                cacheWriteTokens: 0,
                ttftMs: 1_780,
                streamingMs: 21_400,
                hasNativeTiming: true,
                hasExplicitCacheFields: true,
                clientSurface: .antigravity
            ),
            RawUsageTurn(
                conversationID: "smoke-swarm-design",
                stepIndex: 1,
                timestamp: anchor.addingTimeInterval(-6_600),
                rawModelID: "claude-opus-4-6-thinking",
                displayLabel: "Claude Opus 4.6 (Thinking)",
                inputTokens: 24_000,
                outputTokens: 4_200,
                thinkingTokens: 2_100,
                cacheReadTokens: 160_000,
                cacheWriteTokens: 18_000,
                ttftMs: 2_310,
                streamingMs: 36_000,
                hasNativeTiming: true,
                hasExplicitCacheFields: true,
                clientSurface: .antigravity
            ),
            RawUsageTurn(
                conversationID: "smoke-swarm-core",
                stepIndex: 1,
                timestamp: anchor.addingTimeInterval(-5_800),
                rawModelID: "gemini-4-neon-xhigh",
                displayLabel: "Gemini 4 Neon (XHigh)",
                inputTokens: 36_000,
                outputTokens: 4_800,
                thinkingTokens: 2_200,
                cacheReadTokens: 245_000,
                cacheWriteTokens: 0,
                ttftMs: 1_960,
                streamingMs: 34_200,
                hasNativeTiming: true,
                hasExplicitCacheFields: true,
                clientSurface: .antigravity
            ),
            RawUsageTurn(
                conversationID: "smoke-swarm-core",
                stepIndex: 2,
                timestamp: anchor.addingTimeInterval(-4_900),
                rawModelID: "gemini-4-neon",
                displayLabel: "Gemini 4 Neon (High)",
                inputTokens: 19_500,
                outputTokens: 3_600,
                thinkingTokens: 1_450,
                cacheReadTokens: 320_000,
                cacheWriteTokens: 0,
                ttftMs: 1_640,
                streamingMs: 24_500,
                hasNativeTiming: true,
                hasExplicitCacheFields: true,
                clientSurface: .antigravity
            ),
            RawUsageTurn(
                conversationID: "smoke-swarm-ui",
                stepIndex: 1,
                timestamp: anchor.addingTimeInterval(-3_600),
                rawModelID: "gemini-4-neon",
                displayLabel: "Gemini 4 Neon (High)",
                inputTokens: 28_500,
                outputTokens: 3_900,
                thinkingTokens: 1_500,
                cacheReadTokens: 260_000,
                cacheWriteTokens: 0,
                ttftMs: 1_580,
                streamingMs: 26_100,
                hasNativeTiming: true,
                hasExplicitCacheFields: true,
                clientSurface: .antigravity
            ),
            RawUsageTurn(
                conversationID: "smoke-swarm-verify",
                stepIndex: 1,
                timestamp: anchor.addingTimeInterval(-2_400),
                rawModelID: "gemini-4-hydrogen-tiered-high",
                displayLabel: "Gemini 4 Hydrogen (High)",
                inputTokens: 21_000,
                outputTokens: 2_200,
                thinkingTokens: 780,
                cacheReadTokens: 185_000,
                cacheWriteTokens: 0,
                ttftMs: 840,
                streamingMs: 11_900,
                hasNativeTiming: true,
                hasExplicitCacheFields: true,
                clientSurface: .antigravity
            ),
            RawUsageTurn(
                conversationID: "smoke-swarm-root",
                stepIndex: 2,
                timestamp: anchor.addingTimeInterval(-1_200),
                rawModelID: "gemini-4-neon",
                displayLabel: "Gemini 4 Neon (High)",
                inputTokens: 18_000,
                outputTokens: 2_400,
                thinkingTokens: 920,
                cacheReadTokens: 295_000,
                cacheWriteTokens: 0,
                ttftMs: 1_480,
                streamingMs: 18_600,
                hasNativeTiming: true,
                hasExplicitCacheFields: true,
                clientSurface: .antigravity
            )
        ]

        return UsageAggregator.aggregate(
            turns: turns,
            catalog: BundledPricingSnapshot.defaultCatalog,
            timeRange: .days7,
            now: anchor,
            calendar: utc,
            conversationMetadata: metadata
        )
    }
}

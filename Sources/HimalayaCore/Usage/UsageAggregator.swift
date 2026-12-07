public import Foundation
internal import os

/// Exact prefix record counts for all four `UsageTimeRange` windows in a `UsagePreparedIndex`.
/// Enables O(log N) boundary-change detection so time-range caches stay valid indefinitely until
/// a real turn actually ages across a 24H / 7D / 30D cutoff.
public struct UsageTimeRangeWindowCounts: Sendable, Equatable, Hashable {
    public let day24h, days7, days30, all: Int
    public init(day24h: Int, days7: Int, days30: Int, all: Int) { self.day24h = day24h; self.days7 = days7; self.days30 = days30; self.all = all }
    public subscript(_ r: UsageTimeRange) -> Int { switch r { case .day24h: day24h; case .days7: days7; case .days30: days30; case .all: all } }
}

public struct UsageTimeRangeSnapshotBundle: Sendable, Equatable {
    public let referenceDate: Date; public let day24h, days7, days30, all: UsageAggregateSnapshot; public let windowCounts: UsageTimeRangeWindowCounts
    public init(referenceDate: Date, day24h: UsageAggregateSnapshot, days7: UsageAggregateSnapshot, days30: UsageAggregateSnapshot, all: UsageAggregateSnapshot) {
        self.referenceDate = referenceDate; self.day24h = day24h; self.days7 = days7; self.days30 = days30; self.all = all
        self.windowCounts = UsageTimeRangeWindowCounts(day24h: day24h.requests.count, days7: days7.requests.count, days30: days30.requests.count, all: all.requests.count)
    }
    public subscript(_ r: UsageTimeRange) -> UsageAggregateSnapshot { switch r { case .day24h: day24h; case .days7: days7; case .days30: days30; case .all: all } }
}

public struct UsagePreparedIndex: Sendable {
    public let records: [UsageRequestRecord]
    public let recordIndexByKey: [TurnKey: Int]
    public let conversationMetadata: [String: UsageConversationMetadata]
    internal let rows: [UsageAggregator.PreparedTurnRow]
    internal let catalogs: UsageAggregator.SlotCatalogs
    internal let preparedPricingByFamilyID: [String: PricingCatalog.PreparedModelPricing]
    internal let incrementalState: UsageAggregator.IncrementalIndexState?
    internal let accelerator: UsageAggregator.QueryAccelerator?

    internal init(
        records: [UsageRequestRecord], recordIndexByKey: [TurnKey: Int], rows: [UsageAggregator.PreparedTurnRow],
        catalogs: UsageAggregator.SlotCatalogs, preparedPricingByFamilyID: [String: PricingCatalog.PreparedModelPricing] = [:],
        conversationMetadata: [String: UsageConversationMetadata] = [:], incrementalState: UsageAggregator.IncrementalIndexState? = nil,
        accelerator: UsageAggregator.QueryAccelerator? = nil
    ) {
        self.records = records; self.recordIndexByKey = recordIndexByKey; self.rows = rows; self.catalogs = catalogs
        self.preparedPricingByFamilyID = preparedPricingByFamilyID; self.conversationMetadata = conversationMetadata
        self.incrementalState = incrementalState; self.accelerator = accelerator
    }

    public var isEmpty: Bool { records.isEmpty }
    public func resolvePricing(forFamilyID canonicalFamilyID: String, at timestamp: Date?) -> ResolvedModelPricing? { preparedPricingByFamilyID[canonicalFamilyID]?.resolve(at: timestamp) }
    public func windowCount(for timeRange: UsageTimeRange, now: Date) -> Int { timeRange.cutoffDate(relativeTo: now).map { firstIndex(before: $0) } ?? records.count }
    public func windowCount(for preset: UsageRangePreset, now: Date, calendar: Calendar = .current) -> Int { preset.cutoffDate(relativeTo: now, calendar: calendar).map { firstIndex(before: $0) } ?? records.count }

    internal func firstIndex(before cutoff: Date) -> Int {
        let ref = cutoff.timeIntervalSinceReferenceDate; var lo = 0, hi = rows.count
        while lo < hi { let m = lo + (hi - lo) / 2, r = rows[m]; if r.hasTimestamp && r.timestampRef >= ref { lo = m + 1 } else { hi = m } }
        return lo
    }

    public func windowRange(for timeRange: UsageTimeRange, now: Date) -> Range<Int> { 0..<windowCount(for: timeRange, now: now) }
    public func windowRange(for preset: UsageRangePreset, now: Date, calendar: Calendar = .current) -> Range<Int> { 0..<windowCount(for: preset, now: now, calendar: calendar) }
    public func windowRange(for selection: UsageTimeWindowSelection, now: Date, calendar: Calendar = .current) -> Range<Int> {
        switch selection {
        case .preset(let p): return windowRange(for: p, now: now, calendar: calendar)
        case .custom(let c):
            guard let iv = c.dateInterval(calendar: calendar) else { return 0..<0 }
            let lo = firstIndex(before: iv.end), hi = firstIndex(before: iv.start)
            return lo < hi ? (lo..<hi) : (0..<0)
        }
    }

    public func requestsSlice(for selection: UsageTimeWindowSelection, now: Date = Date(), calendar: Calendar = .current) -> ArraySlice<UsageRequestRecord> { records[windowRange(for: selection, now: now, calendar: calendar)] }
    public func requestsSlice(for timeRange: UsageTimeRange, now: Date = Date()) -> ArraySlice<UsageRequestRecord> { records[0..<windowCount(for: timeRange, now: now)] }
    public func windowCounts(now: Date) -> UsageTimeRangeWindowCounts {
        UsageTimeRangeWindowCounts(day24h: windowCount(for: .day24h, now: now), days7: windowCount(for: .days7, now: now), days30: windowCount(for: .days30, now: now), all: records.count)
    }
    public func record(for key: TurnKey, inRange range: Range<Int>) -> UsageRequestRecord? {
        guard let i = recordIndexByKey[key], range.contains(i), i >= 0, i < records.count else { return nil }; return records[i]
    }
    public func record(for key: TurnKey, inWindowCount windowCount: Int) -> UsageRequestRecord? {
        windowCount > 0 ? record(for: key, inRange: 0..<min(windowCount, records.count)) : nil
    }

    public func aggregate(selection: UsageTimeWindowSelection, now: Date = Date(), calendar: Calendar = .current) -> UsageAggregateSnapshot {
        switch selection {
        case .preset(let p): return aggregate(preset: p, now: now, calendar: calendar)
        case .custom(let c):
            let iv = c.dateInterval(calendar: calendar)
            return aggregateSingleRange(timeRange: selection.equivalentTimeRange, range: windowRange(for: selection, now: now, calendar: calendar), includeHourlyBuckets: c.usesHourlyTrend, cutoffDate: iv?.start, windowEndExclusive: iv?.end, paddingWindow: UsageAggregator.TrendPaddingWindow.forCustomRange(c, now: now, calendar: catalogs.calendar), now: now)
        }
    }
    public func aggregate(preset: UsageRangePreset, now: Date = Date(), calendar: Calendar = .current) -> UsageAggregateSnapshot {
        let cutoff = preset.cutoffDate(relativeTo: now, calendar: calendar)
        return aggregateSingleRange(timeRange: preset.equivalentTimeRange, range: 0..<windowCount(for: preset, now: now, calendar: calendar), includeHourlyBuckets: preset.isHourlyChart, cutoffDate: cutoff, windowEndExclusive: nil, paddingWindow: UsageAggregator.TrendPaddingWindow.forPreset(preset, cutoffDate: cutoff, now: now, calendar: catalogs.calendar), now: now)
    }
    public func aggregate(timeRange: UsageTimeRange, now: Date = Date()) -> UsageAggregateSnapshot {
        let cutoff = timeRange.cutoffDate(relativeTo: now)
        return aggregateSingleRange(timeRange: timeRange, range: 0..<windowCount(for: timeRange, now: now), includeHourlyBuckets: timeRange == .day24h, cutoffDate: cutoff, windowEndExclusive: nil, paddingWindow: UsageAggregator.TrendPaddingWindow.forTimeRange(timeRange, cutoffDate: cutoff, now: now), now: now)
    }

    private func aggregateSingleRange(
        timeRange: UsageTimeRange, range: Range<Int>, includeHourlyBuckets: Bool, cutoffDate: Date?,
        windowEndExclusive: Date?, paddingWindow: UsageAggregator.TrendPaddingWindow?, now: Date
    ) -> UsageAggregateSnapshot {
        let isUnboundedAll = (timeRange == .all && range.lowerBound == 0 && range.upperBound == records.count && cutoffDate == nil && windowEndExclusive == nil && !includeHourlyBuckets)
        if isUnboundedAll, let accel = accelerator, let cached = accel.cachedAllTimeSnapshot(now: now, catalogs: catalogs) { return cached }
        let (burnRate, burnDetail) = accelerator?.rolling5hBurnRate(now: now, epochHours: catalogs.epochHours)
            ?? UsageAggregator.computeRolling5hBurnRateWithDetail(now: now, epochHours: catalogs.epochHours)
        let bounds: UsageAggregator.WindowBoundsInfo = (windowEndExclusive != nil && cutoffDate != nil)
            ? UsageAggregator.WindowBoundsInfo.from(interval: DateInterval(start: cutoffDate!, end: max(cutoffDate!.addingTimeInterval(1), windowEndExclusive!)), calendar: catalogs.calendar)
            : UsageAggregator.WindowBoundsInfo.from(cutoffDate: cutoffDate, now: now, calendar: catalogs.calendar)
        let rhythm = UsageAggregator.buildHistoricalRhythm(
            matrixCells: catalogs.allHistoryMatrixCells, days: catalogs.allHistoryDays, timestampedTurnCount: catalogs.allHistoryTimestampedTurnCount,
            windowBounds: bounds, basePairs: catalogs.baseWeekdayHourPairs, referenceNow: now, calendar: catalogs.calendar
        )
        guard !range.isEmpty else {
            return UsageAggregateSnapshot.empty(timeRange: timeRange, generatedAt: now, calendar: catalogs.calendar, rolling5hBurnRate: burnRate, rolling5hBurnRateDetail: burnDetail, historicalRhythm: rhythm, metadataAvailability: catalogs.metadataAvailability)
        }
        var state = UsageAggregator.AggregationState(includeHourlyBuckets: includeHourlyBuckets, catalogs: catalogs, accelerator: accelerator)
        if let accel = accelerator { state.appendRange(range, accelerator: accel, rows: rows) }
        else { let base = range.lowerBound; for i in range { state.append(recordIndex: i, requestIndex: i - base, row: rows[i]) } }
        let windowRequests = (range.lowerBound == 0 && range.upperBound == records.count) ? records : Array(records[range])
        let snap = state.finalize(timeRange: timeRange, cutoffDate: cutoffDate, windowEndExclusive: windowEndExclusive, trendPaddingWindow: paddingWindow, now: now, requests: windowRequests, allRecords: records, allRows: rows, precomputedBurnRate: burnRate, precomputedBurnRateDetail: burnDetail, precomputedHistoricalRhythm: rhythm)
        if isUnboundedAll, let accel = accelerator { accel.storeAllTimeSnapshot(snap) }
        return snap
    }

    public func aggregateAllRanges(now: Date = Date()) -> UsageTimeRangeSnapshotBundle { computeBundle(now: now, previous: nil, upTo: .all) }
    public func resliceChangedRanges(from previous: UsageTimeRangeSnapshotBundle, now: Date = Date(), upTo maxRange: UsageTimeRange = .all) -> UsageTimeRangeSnapshotBundle { computeBundle(now: now, previous: previous, upTo: maxRange) }

    public static func resliceWorkCount(from previous: UsageTimeRangeWindowCounts, to live: UsageTimeRangeWindowCounts, upTo maxRange: UsageTimeRange = .all) -> Int {
        let n24 = live.day24h != previous.day24h, n7 = (maxRange != .day24h) && (live.days7 != previous.days7)
        let n30 = (maxRange == .days30 || maxRange == .all) && (live.days30 != previous.days30), nAll = (maxRange == .all) && (live.all != previous.all)
        return nAll ? live.all : (n30 ? live.days30 : (n7 ? live.days7 : (n24 ? live.day24h : 0)))
    }

    private func computeBundle(now: Date, previous: UsageTimeRangeSnapshotBundle?, upTo maxRange: UsageTimeRange) -> UsageTimeRangeSnapshotBundle {
        let endAll = records.count, end24h = windowCount(for: .day24h, now: now)
        let end7d = (previous == nil || maxRange != .day24h) ? windowCount(for: .days7, now: now) : previous!.windowCounts.days7
        let end30d = (previous == nil || maxRange == .days30 || maxRange == .all) ? windowCount(for: .days30, now: now) : previous!.windowCounts.days30
        let need24h = previous.map { end24h != $0.windowCounts.day24h } ?? true
        let need7d = previous.map { (maxRange != .day24h) && (end7d != $0.windowCounts.days7) } ?? true
        let need30d = previous.map { (maxRange == .days30 || maxRange == .all) && (end30d != $0.windowCounts.days30) } ?? true
        let needAll = previous.map { (maxRange == .all) && (endAll != $0.windowCounts.all) } ?? true
        if let previous, !need24h, !need7d, !need30d, !needAll { return previous }

        let cachedAllHit: UsageAggregateSnapshot? = (needAll && endAll == records.count) ? accelerator?.cachedAllTimeSnapshot(now: now, catalogs: catalogs) : nil
        let maxEnd = (needAll && cachedAllHit == nil) ? endAll : (need30d ? end30d : (need7d ? end7d : (need24h ? end24h : 0)))
        let (burnRate, burnDetail): (UsageBurnRateState, UsageBurnRateDetail) = if let previous, UsageAggregator.epochHourIndex(for: now) == UsageAggregator.epochHourIndex(for: previous.referenceDate) {
            (previous.day24h.rolling5hBurnRate, previous.day24h.rolling5hBurnRateDetail)
        } else {
            accelerator?.rolling5hBurnRate(now: now, epochHours: catalogs.epochHours)
                ?? UsageAggregator.computeRolling5hBurnRateWithDetail(now: now, epochHours: catalogs.epochHours)
        }
        var cachedEnd = -1, cachedRequests: [UsageRequestRecord] = []
        func sliceFor(end: Int) -> [UsageRequestRecord] {
            if end == endAll { return records }
            if end == cachedEnd { return cachedRequests }
            cachedEnd = end; cachedRequests = Array(records[0..<end]); return cachedRequests
        }
        var state = UsageAggregator.AggregationState(includeHourlyBuckets: need24h, catalogs: catalogs, accelerator: accelerator)
        var cursor = 0, sharedRhythm: UsageHistoricalRhythmSnapshot? = nil, sharedHeatmap: UsageCalendarHeatmapSnapshot? = nil

        func stepRange(_ range: UsageTimeRange, end: Int, need: Bool, prevSnapshot: UsageAggregateSnapshot?) -> UsageAggregateSnapshot {
            guard need else { return prevSnapshot! }
            if range == .all, let cachedAllHit { return cachedAllHit }
            let cutoff = range.cutoffDate(relativeTo: now)
            let rhythm: UsageHistoricalRhythmSnapshot
            if let baseR = prevSnapshot?.historicalRhythm ?? sharedRhythm {
                rhythm = UsageAggregator.resliceHistoricalRhythm(reusing: baseR, catalogs: catalogs, cutoffDate: cutoff, now: now)
            } else {
                let built = UsageAggregator.buildHistoricalRhythm(matrixCells: catalogs.allHistoryMatrixCells, days: catalogs.allHistoryDays, timestampedTurnCount: catalogs.allHistoryTimestampedTurnCount, windowBounds: UsageAggregator.WindowBoundsInfo.from(cutoffDate: cutoff, now: now, calendar: catalogs.calendar), basePairs: catalogs.baseWeekdayHourPairs, referenceNow: now, calendar: catalogs.calendar)
                sharedRhythm = built; rhythm = built
            }
            guard end > 0 else {
                return UsageAggregateSnapshot.empty(timeRange: range, generatedAt: now, calendar: catalogs.calendar, rolling5hBurnRate: burnRate, rolling5hBurnRateDetail: burnDetail, historicalRhythm: rhythm, metadataAvailability: catalogs.metadataAvailability)
            }
            let target = min(end, maxEnd)
            if cursor < target {
                if let accel = accelerator { state.appendRange(cursor..<target, accelerator: accel, rows: rows) }
                else { for i in cursor..<target { state.append(recordIndex: i, row: rows[i]) } }
                cursor = target
            }
            let out = state.finalize(
                timeRange: range, cutoffDate: cutoff,
                trendPaddingWindow: range == .all ? nil : UsageAggregator.TrendPaddingWindow.forTimeRange(range, cutoffDate: cutoff, now: now),
                now: now, requests: sliceFor(end: end), allRecords: records, allRows: rows, precomputedBurnRate: burnRate, precomputedBurnRateDetail: burnDetail,
                precomputedHistoricalRhythm: rhythm, previousCalendarHeatmap: prevSnapshot?.calendarHeatmap ?? sharedHeatmap
            )
            if sharedHeatmap == nil { sharedHeatmap = out.calendarHeatmap }
            return out
        }
        let s24 = stepRange(.day24h, end: end24h, need: need24h, prevSnapshot: previous?.day24h)
        state.stopCollectingHourlyBuckets()
        let s7 = stepRange(.days7, end: end7d, need: need7d, prevSnapshot: previous?.days7)
        let s30 = stepRange(.days30, end: end30d, need: need30d, prevSnapshot: previous?.days30)
        let sAll = stepRange(.all, end: endAll, need: needAll, prevSnapshot: previous?.all)
        if needAll, endAll == records.count, cachedAllHit == nil, let accel = accelerator { accel.storeAllTimeSnapshot(sAll) }
        return UsageTimeRangeSnapshotBundle(referenceDate: now, day24h: s24, days7: s7, days30: s30, all: sAll)
    }

    public func filterAndSortRequestIndices(
        in selection: UsageTimeWindowSelection = .preset(.all), now: Date = Date(), calendar: Calendar = .current,
        modelFamilyID: String? = nil, timingFilter: UsageRequestTimingFilter = .all, sortKey: UsageRequestSortKey = .timeDescending,
        focusedBucketInterval: DateInterval? = nil, heatmapDrillFilter: UsageHeatmapDrillFilter? = nil,
        diagnosticFilter: UsageRequestDiagnosticFilter = .all, requestAttributionFilter: UsageRequestAttributionFilter? = nil, searchQuery: String? = nil
    ) -> [Int32] {
        filterAndSortRequestIndices(in: windowRange(for: selection, now: now, calendar: calendar), calendar: calendar, modelFamilyID: modelFamilyID, timingFilter: timingFilter, sortKey: sortKey, focusedBucketInterval: focusedBucketInterval, heatmapDrillFilter: heatmapDrillFilter, diagnosticFilter: diagnosticFilter, requestAttributionFilter: requestAttributionFilter, searchQuery: searchQuery)
    }

    public func filterAndSortRequestIndices(
        in range: Range<Int>, calendar: Calendar = .current, modelFamilyID: String? = nil, timingFilter: UsageRequestTimingFilter = .all,
        sortKey: UsageRequestSortKey = .timeDescending, focusedBucketInterval: DateInterval? = nil, heatmapDrillFilter: UsageHeatmapDrillFilter? = nil,
        diagnosticFilter: UsageRequestDiagnosticFilter = .all, requestAttributionFilter: UsageRequestAttributionFilter? = nil, searchQuery: String? = nil
    ) -> [Int32] {
        guard !range.isEmpty, range.lowerBound >= 0, range.upperBound <= records.count else { return [] }
        let effRange: Range<Int> = focusedBucketInterval.map { iv in
            max(range.lowerBound, firstIndex(before: iv.end))..<min(range.upperBound, firstIndex(before: iv.start))
        } ?? range
        guard !effRange.isEmpty else { return [] }
        if let accel = accelerator {
            return accel.filterAndSortIndices(in: effRange, records: records, rows: rows, catalogs: catalogs, conversationMetadata: conversationMetadata, calendar: calendar, modelFamilyID: modelFamilyID, timingFilter: timingFilter, sortKey: sortKey, heatmapDrillFilter: heatmapDrillFilter, diagnosticFilter: diagnosticFilter, requestAttributionFilter: requestAttributionFilter, searchQuery: searchQuery)
        }
        return UsageAggregator.filterAndSortRequests(Array(records[effRange]), modelFamilyID: modelFamilyID, timingFilter: timingFilter, sortKey: sortKey, assumePreSortedByTimeDescending: true, focusedBucketInterval: nil, heatmapDrillFilter: heatmapDrillFilter, diagnosticFilter: diagnosticFilter, requestAttributionFilter: requestAttributionFilter, searchQuery: searchQuery, conversationMetadata: conversationMetadata, calendar: calendar).compactMap { recordIndexByKey[$0.turnKey].map(Int32.init) }
    }

    public func filterAndSortRequests(
        in selection: UsageTimeWindowSelection = .preset(.all), now: Date = Date(), calendar: Calendar = .current,
        modelFamilyID: String? = nil, timingFilter: UsageRequestTimingFilter = .all, sortKey: UsageRequestSortKey = .timeDescending,
        focusedBucketInterval: DateInterval? = nil, heatmapDrillFilter: UsageHeatmapDrillFilter? = nil,
        diagnosticFilter: UsageRequestDiagnosticFilter = .all, requestAttributionFilter: UsageRequestAttributionFilter? = nil, searchQuery: String? = nil
    ) -> [UsageRequestRecord] {
        let range = windowRange(for: selection, now: now, calendar: calendar)
        guard !range.isEmpty else { return [] }
        let nq = searchQuery?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasFilter = modelFamilyID != nil || timingFilter != .all || focusedBucketInterval != nil || heatmapDrillFilter != nil || diagnosticFilter != .all || requestAttributionFilter != nil || (nq?.isEmpty == false)
        if sortKey == .timeDescending && !hasFilter {
            return (range.lowerBound == 0 && range.upperBound == records.count) ? records : Array(records[range])
        }
        let indices = filterAndSortRequestIndices(in: range, calendar: calendar, modelFamilyID: modelFamilyID, timingFilter: timingFilter, sortKey: sortKey, focusedBucketInterval: focusedBucketInterval, heatmapDrillFilter: heatmapDrillFilter, diagnosticFilter: diagnosticFilter, requestAttributionFilter: requestAttributionFilter, searchQuery: searchQuery)
        return indices.map { records[Int($0)] }
    }
}

/// Pure, deterministic in-memory aggregator computing Antigravity token totals, cache hit rates,
/// weighted decode/E2E/estimated throughput, exact median TTFT, hourly & daily buckets, and exact `Decimal` USD costs.
public enum UsageAggregator {
    /// Default prompt token threshold for tiered long-context pricing when a model omits `contextThresholdTokens`.
    public static let defaultContextThresholdTokens: Int64 = 200_000

    /// Minimum output tokens required for a native-timing step to measure pure decode intervals (`N - 1 >= 1`).
    /// Matches vLLM (`TPOT`), llama.cpp (`n_gen_steps`), and NVIDIA aiperf (`ITL`).
    public static let minimumSpeedOutputTokens: Int64 = 2

    /// Minimum pure streaming duration (ms) required to separate token decode from single-packet flush noise.
    /// Empirically calibrated at 150ms (50–100ms band showed 99.4% buffered bursts / 100% false-positive leakage).
    public static let minimumSpeedStreamingMs: Int64 = 150

    /// Maximum plausible single-step streaming duration (1 hour = 3,600,000ms), isolating laptop sleep / stalled connections.
    public static let maximumSingleStepStreamingMs: Int64 = 3_600_000

    /// Cold-start upper plausibility bound (tok/s) when a model has too few calibration anchors.
    public static let maximumPlausibleStepTokensPerSecond: Double = 3_000.0

    /// Hard physical sanity ceiling (tok/s) preventing malformed/batch-flush blobs from poisoning Tier 1/2 anchors,
    /// while remaining generous for future ultra-fast speculative hardware (up to 20,000 tok/s).
    public static let absolutePhysicalMaxDecodeTPS: Double = 20_000.0

    /// Minimum plausible decode throughput floor (tok/s) in cold-start mode, rejecting stall/sleep outliers.
    public static let minimumPlausibleDecodeTPS: Double = 0.5

    /// Adaptive MAD physical envelope parameters rejecting server-side buffered bursts & stalled streams (H-PATE v2).
    public static let adaptiveEnvelopeMinMultiplier: Double = 1.55
    public static let adaptiveEnvelopeSigmaFactor: Double = 3.5
    public static let adaptiveEnvelopeLowerMultiplier: Double = 0.22
    public static let adaptiveEnvelopeLowerSigmaFactor: Double = 4.5
    public static let adaptiveEnvelopeFallbackMinMultiplier: Double = 2.0
    public static let adaptiveEnvelopeFallbackSigmaFactor: Double = 4.0
    public static let adaptiveEnvelopeMinAnchorSamples: Int = 5
    /// Rolling recent anchor window size preventing stale historical speeds from rejecting future backend speedups.
    public static let adaptiveEnvelopeRollingWindowSize: Int = 200
    public static let adaptiveEnvelopeTier1MinOutputTokens: Int64 = 1_000
    public static let adaptiveEnvelopeTier1MinStreamingMs: Int64 = 2_500
    public static let adaptiveEnvelopeTier2MinOutputTokens: Int64 = 400
    public static let adaptiveEnvelopeTier2MinStreamingMs: Int64 = 1_500
    public static let adaptiveEnvelopeTier3MinOutputTokens: Int64 = 32
    public static let adaptiveEnvelopeTier3MinStreamingMs: Int64 = 300

    /// Fallback multiplier for 1-hour cache writes relative to 5-minute cache writes (`1.6x`).
    public static let cacheWrite1hFallbackMultiplier: Decimal = Decimal(string: "1.6", locale: Locale(identifier: "en_US_POSIX"))!

    /// Maximum parent-chain hops when resolving root ancestor conversations (cycle & depth guard).
    public static let maxParentTraversalDepth: Int = 16

    /// Canonical workspace ID and display name for conversations without an assignable project workspace.
    public static let unassignedWorkspaceID: String = "unassigned"
    public static let unassignedWorkspaceDisplayName: String = "Unassigned"

    /// Computes exact per-turn USD cost breakdown using `Decimal` arithmetic.
    ///
    /// Rules:
    /// - Evaluates long-context tiered pricing strictly per request (`turn.totalPromptTokens > threshold`).
    /// - Falls back proportionally (`baseCacheRead * (inputAbove / baseInput)`) if `cacheReadAboveThreshold` is absent.
    /// - Falls back to `1.6x` of 5m cache write rate if `cacheWrite1h` rate is absent.
    /// - `turn.outputTokens` ALREADY includes `thinkingTokens`; `thinkingTokens` is NEVER billed separately.
    internal final class EffectiveTierPicoRates: Sendable {
        static let maxComponentPico: Int64 = 1_000_000_000_000_000
        let inputPico, outputPico, cacheReadPico, cacheWrite5mPico, cacheWrite1hPico: Int64
        let maxInput, maxOutput, maxCacheRead, maxCacheWrite5m, maxCacheWrite1h: Int64

        init?(rates: PricingCatalog.EffectiveTierRates) {
            guard let i = UsageAggregator.exactPicoPerToken(fromRatePerMillion: rates.inputRate),
                  let o = UsageAggregator.exactPicoPerToken(fromRatePerMillion: rates.outputRate),
                  let cr = UsageAggregator.exactPicoPerToken(fromRatePerMillion: rates.cacheReadRate),
                  let cw5 = UsageAggregator.exactPicoPerToken(fromRatePerMillion: rates.cacheWrite5mRate),
                  let cw1h = UsageAggregator.exactPicoPerToken(fromRatePerMillion: rates.cacheWrite1hRate) else { return nil }
            inputPico = i; outputPico = o; cacheReadPico = cr; cacheWrite5mPico = cw5; cacheWrite1hPico = cw1h
            maxInput = i > 0 ? Self.maxComponentPico / i : Int64.max
            maxOutput = o > 0 ? Self.maxComponentPico / o : Int64.max
            maxCacheRead = cr > 0 ? Self.maxComponentPico / cr : Int64.max
            maxCacheWrite5m = cw5 > 0 ? Self.maxComponentPico / cw5 : Int64.max
            maxCacheWrite1h = cw1h > 0 ? Self.maxComponentPico / cw1h : Int64.max
        }

        @inline(__always) func fits(input: Int64, output: Int64, cacheRead: Int64, cacheWrite5m: Int64, cacheWrite1h: Int64) -> Bool {
            input <= maxInput && output <= maxOutput && cacheRead <= maxCacheRead && cacheWrite5m <= maxCacheWrite5m && cacheWrite1h <= maxCacheWrite1h
        }
    }

    @inline(__always) internal static func exactPicoPerToken(fromRatePerMillion rate: Decimal) -> Int64? {
        if rate.isNaN || rate < .zero { return nil }
        let len = Int(rate._length); if len == 0 { return 0 }; guard len <= 4 else { return nil }
        let m = rate._mantissa
        var mantissa = UInt64(m.0)
        if len >= 2 { mantissa |= UInt64(m.1) << 16 }
        if len >= 3 { mantissa |= UInt64(m.2) << 32 }
        if len >= 4 { mantissa |= UInt64(m.3) << 48 }
        if mantissa == 0 { return 0 }
        var exp = Int(rate._exponent)
        while exp < -6 && (mantissa % 10) == 0 { mantissa /= 10; exp += 1 }
        let shift = exp + 6
        guard shift >= 0, shift < powersOf10UInt64.count else { return nil }
        let (scaled, overflow) = mantissa.multipliedReportingOverflow(by: powersOf10UInt64[shift])
        return (!overflow && scaled <= 1_000_000_000_000) ? Int64(scaled) : nil
    }

    @inline(__always) internal static func decimalFromPico(_ pico: Int64) -> Decimal {
        if pico == 0 { return .zero }
        let neg: UInt32 = pico < 0 ? 1 : 0
        var mag = pico < 0 ? UInt64(bitPattern: ~pico &+ 1) : UInt64(pico)
        var exp: Int32 = -12
        if mag % 1_000_000 == 0 { mag /= 1_000_000; exp += 6 }
        if mag % 1_000 == 0 { mag /= 1_000; exp += 3 }
        while mag % 10 == 0 { mag /= 10; exp += 1 }
        let w0 = UInt16(truncatingIfNeeded: mag), w1 = UInt16(truncatingIfNeeded: mag >> 16), w2 = UInt16(truncatingIfNeeded: mag >> 32), w3 = UInt16(truncatingIfNeeded: mag >> 48)
        return Decimal(_exponent: exp, _length: w3 != 0 ? 4 : (w2 != 0 ? 3 : (w1 != 0 ? 2 : 1)), _isNegative: neg, _isCompact: 1, _reserved: 0, _mantissa: (w0, w1, w2, w3, 0, 0, 0, 0))
    }

    @inline(__always) internal static func fastTokenCostUSD(tokens: Int64, ratePerMillion r: Decimal) -> Decimal {
        guard tokens > 0 else { return .zero }
        if r._isNegative == 0 && r._length >= 1 && r._length <= 2 {
            let m = UInt64(r._mantissa.0) | (r._length == 2 ? (UInt64(r._mantissa.1) << 16) : 0)
            let exp = Int(r._exponent) - 6
            if m > 0 && exp >= -128 && exp <= 100 {
                let (prod, ov) = UInt64(tokens).multipliedReportingOverflow(by: m)
                if !ov && prod > 0 {
                    var mag = prod, e = Int32(exp)
                    if mag % 1_000_000 == 0 && e <= 121 { mag /= 1_000_000; e += 6 }
                    if mag % 1_000 == 0 && e <= 124 { mag /= 1_000; e += 3 }
                    while mag % 10 == 0 && e < 127 { mag /= 10; e += 1 }
                    let w0 = UInt16(truncatingIfNeeded: mag), w1 = UInt16(truncatingIfNeeded: mag >> 16), w2 = UInt16(truncatingIfNeeded: mag >> 32), w3 = UInt16(truncatingIfNeeded: mag >> 48)
                    return Decimal(_exponent: e, _length: w3 != 0 ? 4 : (w2 != 0 ? 3 : (w1 != 0 ? 2 : 1)), _isNegative: 0, _isCompact: 1, _reserved: 0, _mantissa: (w0, w1, w2, w3, 0, 0, 0, 0))
                }
            }
        }
        return tokenCostUSD(tokens: tokens, ratePerMillion: r)
    }

    public static func costForTurn(_ turn: RawUsageTurn, catalog: PricingCatalog) -> TurnCostBreakdown {
        guard let pricing = catalog.resolvePricing(for: turn.rawModelID, displayLabel: turn.displayLabel, at: turn.timestamp) else { return .unpriced }
        return costForTurn(turn, resolvedPricing: pricing)
    }

    public static func costForTurn(_ turn: RawUsageTurn, resolvedPricing pricing: ResolvedModelPricing) -> TurnCostBreakdown {
        let input = UsageTokenLimits.clampField(turn.inputTokens), output = UsageTokenLimits.clampField(turn.outputTokens)
        let cacheRead = UsageTokenLimits.clampField(turn.cacheReadTokens), cw5m = UsageTokenLimits.clampField(turn.cacheWriteTokens), cw1h = UsageTokenLimits.clampField(turn.cacheWrite1hTokens)
        let useAbove = pricing.aboveThreshold != nil && turn.totalPromptTokens > (pricing.contextThresholdTokens ?? defaultContextThresholdTokens), base = pricing.baseRates
        let inR, outR, crR, cw5R, cw1R: Decimal
        if useAbove, let ab = pricing.aboveThreshold {
            inR = ab.inputPerMillion; outR = ab.outputPerMillion; var ratio: Decimal? = nil, ratioReady = false
            @inline(__always) func sc(_ av: Decimal?, _ bv: Decimal?) -> Decimal {
                if let av { return av }; guard let bv else { return .zero }
                if !ratioReady { ratioReady = true; ratio = base.inputPerMillion > .zero ? (ab.inputPerMillion / base.inputPerMillion) : nil }
                return ratio.map { bv * $0 } ?? bv
            }
            crR = cacheRead > 0 ? sc(ab.cacheReadPerMillion, base.cacheReadPerMillion) : .zero
            let cw5Res = (cw5m > 0 || (cw1h > 0 && ab.cacheWrite1hPerMillion == nil)) ? sc(ab.cacheWrite5mPerMillion, base.cacheWrite5mPerMillion) : .zero
            cw5R = cw5m > 0 ? cw5Res : .zero
            cw1R = cw1h > 0 ? (ab.cacheWrite1hPerMillion ?? (cw5Res > .zero ? cw5Res * cacheWrite1hFallbackMultiplier : sc(nil, base.cacheWrite1hPerMillion))) : .zero
        } else {
            inR = base.inputPerMillion; outR = base.outputPerMillion; crR = cacheRead > 0 ? (base.cacheReadPerMillion ?? .zero) : .zero
            let cw5Res = base.cacheWrite5mPerMillion ?? .zero; cw5R = cw5m > 0 ? cw5Res : .zero
            cw1R = cw1h > 0 ? (base.cacheWrite1hPerMillion ?? (cw5Res > .zero ? cw5Res * cacheWrite1hFallbackMultiplier : .zero)) : .zero
        }
        let inU = fastTokenCostUSD(tokens: input, ratePerMillion: inR), outU = fastTokenCostUSD(tokens: output, ratePerMillion: outR)
        let crU = fastTokenCostUSD(tokens: cacheRead, ratePerMillion: crR), cw5U = fastTokenCostUSD(tokens: cw5m, ratePerMillion: cw5R), cw1U = fastTokenCostUSD(tokens: cw1h, ratePerMillion: cw1R)
        var totU = inU; if crU != .zero { totU += crU }; if cw5U != .zero { totU += cw5U }; if cw1U != .zero { totU += cw1U }; if outU != .zero { totU += outU }
        return TurnCostBreakdown(totalUSD: totU, inputUSD: inU, outputUSD: outU, cacheReadUSD: crU, cacheWrite5mUSD: cw5U, cacheWrite1hUSD: cw1U, usedAboveThresholdRates: useAbove, provenance: pricing.provenance)
    }

    private struct TurnCostComputation {
        let breakdown: TurnCostBreakdown
        let totalCostPico, inputCostPico, outputCostPico, cacheReadCostPico, cacheWriteCostPico, cacheNetSavingsPico, longContextSurchargePico: Int64
        let hasFastPico: Bool; let rareDecimals: RareTurnDecimals?
        static let unpriced = TurnCostComputation(breakdown: .unpriced, totalCostPico: 0, inputCostPico: 0, outputCostPico: 0, cacheReadCostPico: 0, cacheWriteCostPico: 0, cacheNetSavingsPico: 0, longContextSurchargePico: 0, hasFastPico: true, rareDecimals: nil)
    }

    private static func computeTurnCost(
        input: Int64, output: Int64, cacheRead: Int64, cacheWrite5m: Int64, cacheWrite1h: Int64,
        totalPrompt: Int64, resolution res: CachedModelResolution, scheduleIndex: Int
    ) -> TurnCostComputation {
        let pp = res.preparedPricing!
        let outcome = scheduleIndex < 0 ? pp.defaultOutcome : pp.preparedSchedules[scheduleIndex].outcome
        let basePico = scheduleIndex < 0 ? res.defaultBasePico : res.schedulePicos[scheduleIndex].base
        let abovePico = scheduleIndex < 0 ? res.defaultAbovePico : res.schedulePicos[scheduleIndex].above
        let useAbove = outcome.aboveEffectiveRates != nil && totalPrompt > outcome.contextThresholdTokens
        let rates = useAbove ? outcome.aboveEffectiveRates! : outcome.baseEffectiveRates
        if let pico = (useAbove ? abovePico : basePico),
           pico.fits(input: input, output: output, cacheRead: cacheRead, cacheWrite5m: cacheWrite5m, cacheWrite1h: cacheWrite1h) {
            let inP = input &* pico.inputPico, outP = output &* pico.outputPico, crP = cacheRead &* pico.cacheReadPico
            let cw5P = cacheWrite5m &* pico.cacheWrite5mPico, cw1hP = cacheWrite1h &* pico.cacheWrite1hPico, cwP = cw5P &+ cw1hP
            let actualPromptP = inP &+ crP &+ cwP, totP = actualPromptP &+ outP
            var savingsP: Int64? = 0
            if cacheRead > 0 || cacheWrite5m > 0 || cacheWrite1h > 0 {
                if totalPrompt <= pico.maxInput {
                    let diff = (totalPrompt &* pico.inputPico) &- actualPromptP
                    savingsP = abs(diff) <= EffectiveTierPicoRates.maxComponentPico ? diff : nil
                } else { savingsP = nil }
            }
            var surchargeP: Int64? = 0
            if useAbove {
                if let bp = basePico, bp.fits(input: input, output: output, cacheRead: cacheRead, cacheWrite5m: cacheWrite5m, cacheWrite1h: cacheWrite1h) {
                    let baseTot = (input &* bp.inputPico) &+ (output &* bp.outputPico) &+ (cacheRead &* bp.cacheReadPico) &+ (cacheWrite5m &* bp.cacheWrite5mPico) &+ (cacheWrite1h &* bp.cacheWrite1hPico)
                    let diff = totP &- baseTot
                    surchargeP = abs(diff) <= EffectiveTierPicoRates.maxComponentPico ? diff : nil
                } else { surchargeP = nil }
            }
            if totP <= EffectiveTierPicoRates.maxComponentPico, cwP <= EffectiveTierPicoRates.maxComponentPico, let netP = savingsP, let surP = surchargeP {
                return TurnCostComputation(
                    breakdown: TurnCostBreakdown(totalUSD: decimalFromPico(totP), inputUSD: decimalFromPico(inP), outputUSD: decimalFromPico(outP), cacheReadUSD: decimalFromPico(crP), cacheWrite5mUSD: decimalFromPico(cw5P), cacheWrite1hUSD: decimalFromPico(cw1hP), usedAboveThresholdRates: useAbove, provenance: outcome.resolved.provenance),
                    totalCostPico: totP, inputCostPico: inP, outputCostPico: outP, cacheReadCostPico: crP, cacheWriteCostPico: cwP, cacheNetSavingsPico: netP, longContextSurchargePico: surP, hasFastPico: true, rareDecimals: nil
                )
            }
        }
        let inU = tokenCostUSD(tokens: input, ratePerMillion: rates.inputRate), outU = tokenCostUSD(tokens: output, ratePerMillion: rates.outputRate)
        let crU = tokenCostUSD(tokens: cacheRead, ratePerMillion: rates.cacheReadRate), cw5U = tokenCostUSD(tokens: cacheWrite5m, ratePerMillion: rates.cacheWrite5mRate), cw1U = tokenCostUSD(tokens: cacheWrite1h, ratePerMillion: rates.cacheWrite1hRate)
        var actualPromptU = inU; if crU != .zero { actualPromptU += crU }; if cw5U != .zero { actualPromptU += cw5U }; if cw1U != .zero { actualPromptU += cw1U }
        var totU = actualPromptU; if outU != .zero { totU += outU }
        let netU = (cacheRead > 0 || cacheWrite5m > 0 || cacheWrite1h > 0) ? tokenCostUSD(tokens: totalPrompt, ratePerMillion: rates.inputRate) - actualPromptU : .zero
        let surU: Decimal = useAbove ? {
            let b = outcome.baseEffectiveRates; var bt = tokenCostUSD(tokens: input, ratePerMillion: b.inputRate)
            for (tok, r) in [(output, b.outputRate), (cacheRead, b.cacheReadRate), (cacheWrite5m, b.cacheWrite5mRate), (cacheWrite1h, b.cacheWrite1hRate)] {
                let c = tokenCostUSD(tokens: tok, ratePerMillion: r); if c != .zero { bt += c }
            }
            return totU - bt
        }() : .zero
        let cwU = cw1U.isZero ? cw5U : (cw5U.isZero ? cw1U : (cw5U + cw1U))
        let bd = TurnCostBreakdown(totalUSD: totU, inputUSD: inU, outputUSD: outU, cacheReadUSD: crU, cacheWrite5mUSD: cw5U, cacheWrite1hUSD: cw1U, usedAboveThresholdRates: useAbove, provenance: outcome.resolved.provenance)
        if let tP = exactPicodollars(from: totU), let iP = exactPicodollars(from: inU), let oP = exactPicodollars(from: outU), let crP = exactPicodollars(from: crU),
           let cwP = exactPicodollars(from: cwU), let netP = exactPicodollars(from: netU), let surP = exactPicodollars(from: surU) {
            return TurnCostComputation(breakdown: bd, totalCostPico: tP, inputCostPico: iP, outputCostPico: oP, cacheReadCostPico: crP, cacheWriteCostPico: cwP, cacheNetSavingsPico: netP, longContextSurchargePico: surP, hasFastPico: true, rareDecimals: nil)
        }
        return TurnCostComputation(
            breakdown: bd, totalCostPico: 0, inputCostPico: 0, outputCostPico: 0, cacheReadCostPico: 0, cacheWriteCostPico: 0, cacheNetSavingsPico: 0, longContextSurchargePico: 0, hasFastPico: false,
            rareDecimals: RareTurnDecimals(totalUSD: totU, inputUSD: inU, outputUSD: outU, cacheReadUSD: crU, cacheWriteUSD: cwU, cacheNetSavingsUSD: netU, longContextSurchargeUSD: surU)
        )
    }

    @inline(__always) private static func tokenCostUSD(tokens: Int64, ratePerMillion: Decimal) -> Decimal {
        guard tokens > 0, ratePerMillion > .zero else { return .zero }
        var p = Decimal(tokens) * ratePerMillion, scaled = Decimal()
        NSDecimalMultiplyByPowerOf10(&scaled, &p, -6, .bankers)
        return scaled
    }

    public static func deduplicateTurns(_ turns: [RawUsageTurn]) -> [RawUsageTurn] {
        var byKey: [TurnKey: RawUsageTurn] = [:]; byKey.reserveCapacity(turns.count)
        for turn in turns {
            let k = turn.turnKey
            if let existing = byKey[k] { if shouldPrefer(turn, over: existing) { byKey[k] = turn } } else { byKey[k] = turn }
        }
        return byKey.keys.sorted().compactMap { byKey[$0] }
    }

    public static func prepareIndex(
        turns: [RawUsageTurn], catalog: PricingCatalog, calendar: Calendar = .current,
        assumeDeduplicated: Bool = false, conversationMetadata: [String: UsageConversationMetadata] = [:]
    ) -> UsagePreparedIndex {
        buildPreparedIndex(turns: turns, catalog: catalog, calendar: calendar, assumeDeduplicated: assumeDeduplicated, conversationMetadata: conversationMetadata, captureIncrementalState: true, buildQueryAccelerators: true)
    }

    internal static func buildPreparedIndex(
        turns: [RawUsageTurn], catalog: PricingCatalog, calendar: Calendar = .current,
        assumeDeduplicated: Bool = false, conversationMetadata: [String: UsageConversationMetadata] = [:],
        captureIncrementalState: Bool, buildQueryAccelerators: Bool
    ) -> UsagePreparedIndex {
        let resolver = ConversationTreeResolver(metadata: conversationMetadata)
        var modelCache: [ModelLookupCacheKey: CachedModelResolution] = [:], dayKeyCache = DayKeyCache(calendar: calendar), slotBuilder = SlotCatalogBuilder()
        var sourceIndices: [Int32] = []
        if !turns.isEmpty {
            if assumeDeduplicated {
                sourceIndices.reserveCapacity(turns.count)
                for i in turns.indices where !turns[i].isEmptyUsage { sourceIndices.append(Int32(i)) }
            } else {
                var idxByKey: [TurnKey: Int32] = [:]; idxByKey.reserveCapacity(turns.count)
                for i in turns.indices {
                    let t = turns[i], k = t.turnKey
                    if let ex = idxByKey[k] { if shouldPrefer(t, over: turns[Int(ex)]) { idxByKey[k] = Int32(i) } } else { idxByKey[k] = Int32(i) }
                }
                sourceIndices.reserveCapacity(idxByKey.count)
                for rawIdx in idxByKey.values where !turns[Int(rawIdx)].isEmptyUsage { sourceIndices.append(rawIdx) }
            }
        }
        let count = sourceIndices.count, needKeyMap = captureIncrementalState || buildQueryAccelerators
        var records: [UsageRequestRecord] = [], rows: [PreparedTurnRow] = [], sourceTurns: [RawUsageTurn] = []
        var indexByKey: [TurnKey: Int] = [:], rareByIdx: [Int: RareTurnDecimals] = [:], pricingByFamily: [String: PricingCatalog.PreparedModelPricing] = [:]
        var sharedGenCounts: [SharedGenerationKey: Int] = [:], familyAnchors: [String: AnchorPoolState] = [:], tierAnchors: [CalibrationTierKey: AnchorPoolState] = [:]
        var familyBounds: [String: SpeedEnvelopeBounds] = [:], tierBounds: [CalibrationTierKey: SpeedEnvelopeBounds] = [:]
        var epochHours: [EpochHourRecord] = [], matrixCells = [MatrixCellAccumulator](repeating: MatrixCellAccumulator(), count: 168), historyDays: [HistoricalDayRecord] = [], historyTurnCount = 0

        if count > 0 {
            var turnResolutions: [CachedModelResolution] = [], order: [TimeIndexSortKey] = [], anchorCandidates: [(idx: Int, output: Int64, streamingMs: Int64)] = []
            turnResolutions.reserveCapacity(count); order.reserveCapacity(count)
            var lastRaw = "", lastLabel: String? = nil, lastRes: CachedModelResolution? = nil
            for pos in sourceIndices.indices {
                let rawIdx = sourceIndices[pos], t = turns[Int(rawIdx)], res: CachedModelResolution
                if let lr = lastRes, t.rawModelID == lastRaw && t.displayLabel == lastLabel { res = lr }
                else { res = resolveCachedModel(rawModelID: t.rawModelID, displayLabel: t.displayLabel, catalog: catalog, modelCache: &modelCache); lastRaw = t.rawModelID; lastLabel = t.displayLabel; lastRes = res }
                turnResolutions.append(res)
                order.append(TimeIndexSortKey(timestamp: t.timestamp?.timeIntervalSinceReferenceDate ?? 0, pos: Int32(pos), turnIdx: rawIdx, hasTimestamp: t.timestamp != nil))
                if t.hasNativeTiming {
                    if let k = sharedGenKey(for: t) { sharedGenCounts[k, default: 0] += 1 }
                    if let ms = t.streamingMs, ms >= adaptiveEnvelopeTier3MinStreamingMs, ms <= maximumSingleStepStreamingMs {
                        let out = UsageTokenLimits.clampField(t.outputTokens); if out >= adaptiveEnvelopeTier3MinOutputTokens { anchorCandidates.append((pos, out, ms)) }
                    }
                }
            }
            var sharedKeys: Set<SharedGenerationKey> = []; if !sharedGenCounts.isEmpty { for (k, v) in sharedGenCounts where v >= 2 { sharedKeys.insert(k) } }
            for c in anchorCandidates {
                let t = turns[Int(sourceIndices[c.idx])]; if !sharedKeys.isEmpty, let k = sharedGenKey(for: t), sharedKeys.contains(k) { continue }
                let rate = Double(c.output - 1) / (Double(c.streamingMs) / 1_000.0); guard rate.isFinite, rate >= minimumPlausibleDecodeTPS, rate <= absolutePhysicalMaxDecodeTPS else { continue }
                let res = turnResolutions[c.idx], tsRef = t.timestamp?.timeIntervalSinceReferenceDate ?? -.infinity, fam = res.normalized.canonicalFamilyID
                familyAnchors[fam, default: AnchorPoolState()].append(timestampRef: tsRef, rate: rate, output: c.output, streamingMs: c.streamingMs)
                tierAnchors[CalibrationTierKey(familyID: fam, effortTier: res.effortTier), default: AnchorPoolState()].append(timestampRef: tsRef, rate: rate, output: c.output, streamingMs: c.streamingMs)
            }
            familyBounds.reserveCapacity(familyAnchors.count); for (f, p) in familyAnchors { if let b = computeBounds(from: p) { familyBounds[f] = b } }
            tierBounds.reserveCapacity(tierAnchors.count); for (tk, p) in tierAnchors { if let b = computeBounds(from: p) { tierBounds[tk] = b } }
            order.sort { isRowOrderedBefore(lhsHasTimestamp: $0.hasTimestamp, lhsTimestampRef: $0.timestamp, lhsTurnKey: turns[Int($0.turnIdx)].turnKey, rhsHasTimestamp: $1.hasTimestamp, rhsTimestampRef: $1.timestamp, rhsTurnKey: turns[Int($1.turnIdx)].turnKey) }

            pricingByFamily.reserveCapacity(modelCache.count)
            var boundsByRes: [ObjectIdentifier: SpeedEnvelopeBounds] = [:]; boundsByRes.reserveCapacity(modelCache.count)
            for r in modelCache.values {
                let f = r.normalized.canonicalFamilyID; if let p = r.preparedPricing { pricingByFamily[f] = p }
                boundsByRes[ObjectIdentifier(r)] = tierBounds[CalibrationTierKey(familyID: f, effortTier: r.effortTier)] ?? familyBounds[f] ?? SpeedEnvelopeBounds.coldStartDefault
            }

            records.reserveCapacity(count); rows.reserveCapacity(count)
            if captureIncrementalState { sourceTurns.reserveCapacity(count) }
            if needKeyMap { indexByKey.reserveCapacity(count) }
            epochHours.reserveCapacity(min(count, 1_536)); historyDays.reserveCapacity(256)
            var hourLocByEpoch: [Int64: Int] = [:]; hourLocByEpoch.reserveCapacity(min(count, 1_536))
            var dayLocalMap = [Int](repeating: -1, count: 64), lastHourEpoch: Int64 = Int64.min, lastHourLoc = -1, lastBoundsRes: CachedModelResolution? = nil, lastBounds = SpeedEnvelopeBounds.coldStartDefault
            let checkShared = !sharedKeys.isEmpty

            for outIdx in 0..<count {
                let k = order[outIdx], t = turns[Int(k.turnIdx)], res = turnResolutions[Int(k.pos)]
                let isShared: Bool = if checkShared, let sg = sharedGenKey(for: t), sharedKeys.contains(sg) { true } else { false }
                let bounds: SpeedEnvelopeBounds; if lastBoundsRes === res { bounds = lastBounds } else { bounds = boundsByRes[ObjectIdentifier(res)] ?? SpeedEnvelopeBounds.coldStartDefault; lastBoundsRes = res; lastBounds = bounds }
                let pair = prepareTurn(t, resolution: res, conversationResolver: resolver, dayKeyCache: &dayKeyCache, slotBuilder: &slotBuilder, lowerDecodeTPS: bounds.lowerDecodeTPS, upperDecodeTPS: bounds.upperDecodeTPS, isSharedGenerationTiming: isShared, keepSourceTurn: false)
                let row = pair.row
                records.append(pair.record); rows.append(row); if captureIncrementalState { sourceTurns.append(t) }
                if needKeyMap { indexByKey[pair.record.turnKey] = outIdx }; if let rare = pair.rareDecimals { rareByIdx[outIdx] = rare }
                if row.hasTimestamp {
                    historyTurnCount += 1; let rare = pair.rareDecimals, hIdx = row.hourEpochIndex
                    if lastHourLoc >= 0 && lastHourEpoch == hIdx { appendEpochHour(&epochHours[lastHourLoc], row: row, rare: rare) }
                    else if let exLoc = hourLocByEpoch[hIdx] { lastHourEpoch = hIdx; lastHourLoc = exLoc; appendEpochHour(&epochHours[exLoc], row: row, rare: rare) }
                    else {
                        let loc = epochHours.count; hourLocByEpoch[hIdx] = loc; lastHourEpoch = hIdx; lastHourLoc = loc
                        epochHours.append(EpochHourRecord(hourEpochIndex: hIdx, requestCount: 0, pricedRequestCount: 0, unpricedRequestCount: 0, totalTokens: 0, totalCostUSD: FastDecimalSum()))
                        appendEpochHour(&epochHours[loc], row: row, rare: rare)
                    }
                    if row.localWeekdayMon0 < 7 && row.localHour < 24 { matrixCells[Int(row.localWeekdayMon0) * 24 + Int(row.localHour)].appendRow(row, rare: rare) }
                    let dSlot = Int(row.daySlot)
                    if dSlot >= 0 {
                        if dSlot >= dayLocalMap.count { dayLocalMap.append(contentsOf: repeatElement(-1, count: dSlot + 64 - dayLocalMap.count)) }
                        var loc = dayLocalMap[dSlot]
                        if loc < 0 { loc = historyDays.count; dayLocalMap[dSlot] = loc; let info = slotBuilder.dayTable.items[dSlot]; historyDays.append(HistoricalDayRecord(dayKey: info.dayKey, dayStart: info.dayStart, civilDayNumber: info.civilDayNumber, requestCount: 0, pricedRequestCount: 0, unpricedRequestCount: 0, totalTokens: 0, totalCostUSD: FastDecimalSum())) }
                        appendHistoricalDay(&historyDays[loc], row: row, rare: rare)
                    }
                }
            }
            historyDays.sort { $0.civilDayNumber < $1.civilDayNumber }
            epochHours.sort { $0.hourEpochIndex < $1.hourEpochIndex }
        }
        let catalogs = slotBuilder.finalize(calendar: calendar, epochHours: epochHours, metadataAvailability: .from(summaryCount: conversationMetadata.count), rareDecimalsByRecordIndex: rareByIdx, allHistoryMatrixCells: matrixCells, allHistoryDays: historyDays, allHistoryTimestampedTurnCount: historyTurnCount)
        let incState = captureIncrementalState ? IncrementalIndexState(pricingCatalog: catalog, sourceTurns: sourceTurns, modelCache: modelCache, dayKeyCache: dayKeyCache, slotLookups: slotBuilder.exportLookupMaps(), conversationResolver: resolver, sharedGenCounts: sharedGenCounts, familyAnchors: familyAnchors, tierAnchors: tierAnchors, familyBounds: familyBounds, tierBounds: tierBounds) : nil
        return makePreparedIndex(records: records, recordIndexByKey: indexByKey, rows: rows, catalogs: catalogs, pricingByFamily: pricingByFamily, conversationMetadata: conversationMetadata, incrementalState: incState, buildQueryAccelerators: buildQueryAccelerators)
    }

    internal struct SpeedBlockPatch {
        let newRowIdx, modelSlot: Int32; let decodeOutputDelta, decodeMsDelta, e2eOutputDelta, e2eMsDelta: Int64; let decodeCountDelta, e2eCountDelta: Int
    }
    internal struct IncrementalAcceleratorReuse { let previous: QueryAccelerator; let firstTailPrevIdx, tailShift: Int; let speedPatches: [SpeedBlockPatch] }

    private static func makePreparedIndex(
        records: [UsageRequestRecord], recordIndexByKey: [TurnKey: Int], rows: [PreparedTurnRow], catalogs: SlotCatalogs,
        pricingByFamily: [String: PricingCatalog.PreparedModelPricing], conversationMetadata: [String: UsageConversationMetadata],
        incrementalState: IncrementalIndexState?, buildQueryAccelerators: Bool, incrementalReuse: IncrementalAcceleratorReuse? = nil
    ) -> UsagePreparedIndex {
        UsagePreparedIndex(
            records: records, recordIndexByKey: recordIndexByKey, rows: rows, catalogs: catalogs,
            preparedPricingByFamilyID: pricingByFamily, conversationMetadata: conversationMetadata, incrementalState: incrementalState,
            accelerator: buildQueryAccelerators ? buildQueryAccelerator(records: records, rows: rows, catalogs: catalogs, incrementalReuse: incrementalReuse) : nil
        )
    }

    public static func updatePreparedIndex(
        previous: UsagePreparedIndex, turns: [RawUsageTurn], pricingCatalog: PricingCatalog,
        calendar: Calendar = .current, conversationMetadata: [String: UsageConversationMetadata] = [:]
    ) -> (index: UsagePreparedIndex, usedIncrementalPath: Bool) {
        @inline(__always) func fullRebuild() -> (index: UsagePreparedIndex, usedIncrementalPath: Bool) {
            (prepareIndex(turns: turns, catalog: pricingCatalog, calendar: calendar, assumeDeduplicated: false, conversationMetadata: conversationMetadata), false)
        }
        guard !previous.records.isEmpty, !turns.isEmpty, calendar == previous.catalogs.calendar,
              let prevState = previous.incrementalState, prevState.sourceTurns.count == previous.records.count,
              prevState.pricingCatalog == pricingCatalog else { return fullRebuild() }

        let previousCount = previous.records.count
        var seenMask = [UInt8](repeating: 0, count: previousCount), seenExisting = 0
        var modifiedByPrevIdx: [Int: RawUsageTurn] = [:], addedByKey: [TurnKey: RawUsageTurn] = [:]
        for turn in turns {
            let key = turn.turnKey
            if let prevIdx = previous.recordIndexByKey[key] {
                let st = seenMask[prevIdx]
                if st == 0 {
                    seenExisting += 1
                    if turn == prevState.sourceTurns[prevIdx] { seenMask[prevIdx] = 1 } else { seenMask[prevIdx] = 2; modifiedByPrevIdx[prevIdx] = turn }
                } else if st == 1 {
                    let ex = prevState.sourceTurns[prevIdx]
                    if turn != ex && shouldPrefer(turn, over: ex) { seenMask[prevIdx] = 2; modifiedByPrevIdx[prevIdx] = turn }
                } else if let ex = modifiedByPrevIdx[prevIdx], shouldPrefer(turn, over: ex) {
                    if turn == prevState.sourceTurns[prevIdx] { seenMask[prevIdx] = 1; modifiedByPrevIdx.removeValue(forKey: prevIdx) }
                    else { modifiedByPrevIdx[prevIdx] = turn }
                }
            } else if let ex = addedByKey[key] {
                if shouldPrefer(turn, over: ex) { addedByKey[key] = turn }
            } else { addedByKey[key] = turn }
        }
        guard seenExisting == previousCount else { return fullRebuild() }
        for m in modifiedByPrevIdx.values where m.isEmptyUsage { return fullRebuild() }

        var addedTurns: [RawUsageTurn] = []; addedTurns.reserveCapacity(addedByKey.count)
        for t in addedByKey.values where !t.isEmptyUsage { addedTurns.append(t) }
        let deltaCount = modifiedByPrevIdx.count + addedTurns.count
        guard deltaCount <= max(128, previousCount / 8) else { return fullRebuild() }

        let metadataChanged = (conversationMetadata != previous.conversationMetadata)
        if deltaCount == 0 {
            return (!metadataChanged ? previous : rebuildConversationMetadataOnly(previous: previous, prevState: prevState, conversationMetadata: conversationMetadata), true)
        }

        var modelCache = prevState.modelCache, dayKeyCache = prevState.dayKeyCache, sharedGenCounts = prevState.sharedGenCounts
        var familyAnchors = prevState.familyAnchors, tierAnchors = prevState.tierAnchors, familyBounds = prevState.familyBounds, tierBounds = prevState.tierBounds
        let resolver = metadataChanged ? ConversationTreeResolver(metadata: conversationMetadata) : prevState.conversationResolver
        var slotBuilder = SlotCatalogBuilder(from: previous.catalogs, lookups: prevState.slotLookups, resetConversationSlots: metadataChanged)
        var touchedGen: Set<SharedGenerationKey> = [], affectedFams: Set<String> = [], invalidatedFams: Set<String> = []
        var deltaEntries: [(turn: RawUsageTurn, resolution: CachedModelResolution)] = []; deltaEntries.reserveCapacity(deltaCount)

        for (prevIdx, newTurn) in modifiedByPrevIdx {
            let oldFam = previous.records[prevIdx].canonicalFamilyID
            invalidatedFams.insert(oldFam); affectedFams.insert(oldFam)
            let res = resolveCachedModel(rawModelID: newTurn.rawModelID, displayLabel: newTurn.displayLabel, catalog: pricingCatalog, modelCache: &modelCache)
            affectedFams.insert(res.normalized.canonicalFamilyID); deltaEntries.append((newTurn, res))
            let ok = sharedGenKey(for: prevState.sourceTurns[prevIdx]), nk = sharedGenKey(for: newTurn)
            if ok != nk {
                if let ok { let n = max(0, (sharedGenCounts[ok] ?? 0) - 1); if n == 0 { sharedGenCounts.removeValue(forKey: ok) } else { sharedGenCounts[ok] = n }; touchedGen.insert(ok) }
                if let nk { sharedGenCounts[nk, default: 0] += 1; touchedGen.insert(nk) }
            }
        }
        for newTurn in addedTurns {
            let res = resolveCachedModel(rawModelID: newTurn.rawModelID, displayLabel: newTurn.displayLabel, catalog: pricingCatalog, modelCache: &modelCache)
            affectedFams.insert(res.normalized.canonicalFamilyID); deltaEntries.append((newTurn, res))
            if let nk = sharedGenKey(for: newTurn) { sharedGenCounts[nk, default: 0] += 1; touchedGen.insert(nk) }
        }
        let flippedKeys = Set(touchedGen.filter { ((prevState.sharedGenCounts[$0] ?? 0) >= 2) != ((sharedGenCounts[$0] ?? 0) >= 2) })
        var survivingFlipped: Set<Int> = []
        if !flippedKeys.isEmpty {
            for i in 0..<previousCount where seenMask[i] == 1 {
                if let k = sharedGenKey(for: prevState.sourceTurns[i]), flippedKeys.contains(k) {
                    survivingFlipped.insert(i); let f = previous.records[i].canonicalFamilyID; invalidatedFams.insert(f); affectedFams.insert(f)
                }
            }
        }
        if !invalidatedFams.isEmpty {
            var invSlots: Set<Int32> = []
            for f in invalidatedFams {
                familyAnchors.removeValue(forKey: f)
                for t in UsageEffortTier.allCases { tierAnchors.removeValue(forKey: CalibrationTierKey(familyID: f, effortTier: t)) }
                if let s = prevState.slotLookups.modelSlotByFamilyID[f] { invSlots.insert(s) }
            }
            if !invSlots.isEmpty {
                for i in 0..<previousCount where seenMask[i] == 1 && invSlots.contains(previous.rows[i].modelSlot) {
                    appendAnchorIfEligible(turn: prevState.sourceTurns[i], familyID: previous.records[i].canonicalFamilyID, effortTier: UsageEffortTier.fromSlotIndex(previous.rows[i].effortSlot), sharedGenCounts: sharedGenCounts, familyAnchors: &familyAnchors, tierAnchors: &tierAnchors)
                }
            }
        }
        for e in deltaEntries {
            appendAnchorIfEligible(turn: e.turn, familyID: e.resolution.normalized.canonicalFamilyID, effortTier: e.resolution.effortTier, sharedGenCounts: sharedGenCounts, familyAnchors: &familyAnchors, tierAnchors: &tierAnchors)
        }
        var changedSlotEffortMask: [Int32: UInt8] = [:]
        for f in affectedFams {
            let oldF = prevState.familyBounds[f], newF = familyAnchors[f].flatMap { computeBounds(from: $0) }
            if let newF { familyBounds[f] = newF } else { familyBounds.removeValue(forKey: f) }
            var mask: UInt8 = 0
            for t in UsageEffortTier.allCases {
                let tk = CalibrationTierKey(familyID: f, effortTier: t), oldT = prevState.tierBounds[tk], newT = tierAnchors[tk].flatMap { computeBounds(from: $0) }
                if let newT { tierBounds[tk] = newT } else { tierBounds.removeValue(forKey: tk) }
                if (newT ?? newF ?? SpeedEnvelopeBounds.coldStartDefault) != (oldT ?? oldF ?? SpeedEnvelopeBounds.coldStartDefault) { mask |= (UInt8(1) << t.slotIndex) }
            }
            if mask != 0, let ms = prevState.slotLookups.modelSlotByFamilyID[f] { changedSlotEffortMask[ms] = mask }
        }
        var deltaPrepared: [PreparedRecordPair] = []; deltaPrepared.reserveCapacity(deltaEntries.count)
        for e in deltaEntries {
            let f = e.resolution.normalized.canonicalFamilyID
            let bounds = tierBounds[CalibrationTierKey(familyID: f, effortTier: e.resolution.effortTier)] ?? familyBounds[f] ?? SpeedEnvelopeBounds.coldStartDefault
            let sg = sharedGenKey(for: e.turn), isShared = (sg != nil) && ((sharedGenCounts[sg!] ?? 0) >= 2)
            deltaPrepared.append(prepareTurn(e.turn, resolution: e.resolution, conversationResolver: resolver, dayKeyCache: &dayKeyCache, slotBuilder: &slotBuilder, lowerDecodeTPS: bounds.lowerDecodeTPS, upperDecodeTPS: bounds.upperDecodeTPS, isSharedGenerationTiming: isShared))
        }
        deltaPrepared.sort { isRowOrderedBefore(lhsHasTimestamp: $0.row.hasTimestamp, lhsTimestampRef: $0.row.timestampRef, lhsTurnKey: $0.record.turnKey, rhsHasTimestamp: $1.row.hasTimestamp, rhsTimestampRef: $1.row.timestampRef, rhsTurnKey: $1.record.turnKey) }

        let finalCount = (previousCount - modifiedByPrevIdx.count) + deltaPrepared.count, m = deltaPrepared.count
        let pureAdditions = modifiedByPrevIdx.isEmpty && (finalCount == previousCount + m)
        let hasSpeedRefresh = !changedSlotEffortMask.isEmpty || !survivingFlipped.isEmpty, hasPrevRare = !previous.catalogs.rareDecimalsByRecordIndex.isEmpty
        var newRecords: [UsageRequestRecord] = [], newRows: [PreparedTurnRow] = [], newSourceTurns: [RawUsageTurn] = []
        var newIndexByKey: [TurnKey: Int] = [:], newRareByIdx: [Int: RareTurnDecimals] = [:], reuseSpec: IncrementalAcceleratorReuse? = nil
        newRecords.reserveCapacity(finalCount); newRows.reserveCapacity(finalCount); newSourceTurns.reserveCapacity(finalCount)

        if pureAdditions && !metadataChanged && m > 0 {
            var beforePrev = [Int](repeating: 0, count: m), loHint = 0
            for k in 0..<m {
                let d = deltaPrepared[k]; var lo = loHint, hi = previousCount
                while lo < hi { let mid = lo + (hi - lo) >> 1; if isRowOrderedBefore(lhsHasTimestamp: d.row.hasTimestamp, lhsTimestampRef: d.row.timestampRef, lhsTurnKey: d.record.turnKey, rhsHasTimestamp: previous.rows[mid].hasTimestamp, rhsTimestampRef: previous.rows[mid].timestampRef, rhsTurnKey: previous.records[mid].turnKey) { hi = mid } else { lo = mid + 1 } }
                beforePrev[k] = lo; loHint = lo
            }
            let firstPrev = beforePrev[0], tailPrevStart = beforePrev[m - 1]
            if firstPrev > 0 { newRecords.append(contentsOf: previous.records[0..<firstPrev]); newRows.append(contentsOf: previous.rows[0..<firstPrev]); newSourceTurns.append(contentsOf: prevState.sourceTurns[0..<firstPrev]) }
            for k in 0..<m {
                let segLo = (k == 0 ? firstPrev : beforePrev[k - 1]), segHi = beforePrev[k]
                if segHi > segLo { newRecords.append(contentsOf: previous.records[segLo..<segHi]); newRows.append(contentsOf: previous.rows[segLo..<segHi]); newSourceTurns.append(contentsOf: prevState.sourceTurns[segLo..<segHi]) }
                let p = deltaPrepared[k]; newRecords.append(p.record); newRows.append(p.row); if let st = p.sourceTurn { newSourceTurns.append(st) }
            }
            if tailPrevStart < previousCount { newRecords.append(contentsOf: previous.records[tailPrevStart..<previousCount]); newRows.append(contentsOf: previous.rows[tailPrevStart..<previousCount]); newSourceTurns.append(contentsOf: prevState.sourceTurns[tailPrevStart..<previousCount]) }
            if hasPrevRare { for (oldI, r) in previous.catalogs.rareDecimalsByRecordIndex { newRareByIdx[oldI >= tailPrevStart ? (oldI + m) : (oldI < firstPrev ? oldI : oldI + upperBoundInt(beforePrev, target: oldI))] = r } }
            for k in 0..<m { if let r = deltaPrepared[k].rareDecimals { newRareByIdx[beforePrev[k] + k] = r } }
            if tailPrevStart == 0 {
                newIndexByKey = previous.recordIndexByKey.mapValues { $0 + m }; for k in 0..<m { newIndexByKey[deltaPrepared[k].record.turnKey] = k }
            } else if (tailPrevStart - firstPrev) <= 1_024 {
                newIndexByKey = previous.recordIndexByKey.mapValues { $0 >= tailPrevStart ? ($0 + m) : $0 }; for outIdx in firstPrev..<(tailPrevStart + m) { newIndexByKey[newRecords[outIdx].turnKey] = outIdx }
            } else {
                newIndexByKey = previous.recordIndexByKey.mapValues { $0 >= tailPrevStart ? ($0 + m) : ($0 < firstPrev ? $0 : $0 + UsageAggregator.upperBoundInt(beforePrev, target: $0)) }; for k in 0..<m { newIndexByKey[deltaPrepared[k].record.turnKey] = beforePrev[k] + k }
            }

            var speedPatches: [SpeedBlockPatch] = []
            if hasSpeedRefresh {
                let modelCnt = slotBuilder.models.count; var changedMaskBySlot = [UInt8](repeating: 0, count: modelCnt)
                var boundsTable = [SpeedEnvelopeBounds](repeating: SpeedEnvelopeBounds.coldStartDefault, count: modelCnt * 5)
                for (ms, mask) in changedSlotEffortMask where Int(ms) < modelCnt {
                    changedMaskBySlot[Int(ms)] = mask; let f = slotBuilder.models[Int(ms)].canonicalFamilyID, fb = familyBounds[f]
                    for t in UsageEffortTier.allCases where (mask & (UInt8(1) << t.slotIndex)) != 0 { boundsTable[Int(ms) * 5 + Int(t.slotIndex)] = tierBounds[CalibrationTierKey(familyID: f, effortTier: t)] ?? fb ?? SpeedEnvelopeBounds.coldStartDefault }
                }
                let prevMSlots = previous.accelerator?.modelSlot, checkFlipped = !survivingFlipped.isEmpty, tailOutStart = tailPrevStart + m
                for seg in 0...m {
                    let pLo = (seg == 0 ? 0 : beforePrev[seg - 1]), pHi = (seg == m ? previousCount : beforePrev[seg])
                    for pIdx in pLo..<pHi {
                        let mSlot = Int(prevMSlots != nil ? prevMSlots![pIdx] : previous.rows[pIdx].modelSlot), mask = mSlot < modelCnt ? changedMaskBySlot[mSlot] : 0
                        let flipped = checkFlipped && survivingFlipped.contains(pIdx); if mask == 0 && !flipped { continue }
                        let outIdx = pIdx + seg, turn = newSourceTurns[outIdx]; guard turn.hasNativeTiming else { continue }
                        var row = newRows[outIdx]; let eb = mask & (UInt8(1) << row.effortSlot); if eb == 0 && !flipped { continue }
                        var rec = newRecords[outIdx]
                        let b = eb != 0 ? boundsTable[mSlot * 5 + Int(row.effortSlot)] : (tierBounds[CalibrationTierKey(familyID: rec.canonicalFamilyID, effortTier: UsageEffortTier.fromSlotIndex(row.effortSlot))] ?? familyBounds[rec.canonicalFamilyID] ?? SpeedEnvelopeBounds.coldStartDefault)
                        let res = refreshTurnSpeedIfNeeded(rec: &rec, row: &row, turn: turn, bounds: b, sharedGenCounts: sharedGenCounts)
                        if res.changed {
                            newRecords[outIdx] = rec; newRows[outIdx] = row; let qs = row.qualifiedStreamingMs, qe = row.qualifiedE2EDurationMs
                            if outIdx >= tailOutStart && (qs != res.oldQS || qe != res.oldQE) {
                                let ot = row.outputTokens, db = max(0, ot - 1)
                                speedPatches.append(SpeedBlockPatch(newRowIdx: Int32(outIdx), modelSlot: row.modelSlot, decodeOutputDelta: (qs >= 0 ? db : 0) - (res.oldQS >= 0 ? db : 0), decodeMsDelta: (qs >= 0 ? qs : 0) - (res.oldQS >= 0 ? res.oldQS : 0), e2eOutputDelta: (qe > 0 ? ot : 0) - (res.oldQE > 0 ? ot : 0), e2eMsDelta: (qe > 0 ? qe : 0) - (res.oldQE > 0 ? res.oldQE : 0), decodeCountDelta: (qs >= 0 ? 1 : 0) - (res.oldQS >= 0 ? 1 : 0), e2eCountDelta: (qe > 0 ? 1 : 0) - (res.oldQE > 0 ? 1 : 0)))
                            }
                        }
                    }
                }
            }
            if let prevAccel = previous.accelerator { reuseSpec = IncrementalAcceleratorReuse(previous: prevAccel, firstTailPrevIdx: tailPrevStart, tailShift: m, speedPatches: speedPatches) }
        } else {
            newIndexByKey.reserveCapacity(finalCount); var prevCur = 0, deltaCur = 0
            @inline(__always) func advancePrev() { while prevCur < previousCount && seenMask[prevCur] != 1 { prevCur += 1 } }; advancePrev()
            func emitSurviving(_ idx: Int) {
                let outIdx = newRecords.count; var rec = previous.records[idx], row = previous.rows[idx]; let turn = prevState.sourceTurns[idx]
                if hasSpeedRefresh && turn.hasNativeTiming && ((changedSlotEffortMask[row.modelSlot].map { ($0 & (UInt8(1) << row.effortSlot)) != 0 } ?? false) || survivingFlipped.contains(idx)) {
                    let f = rec.canonicalFamilyID, b = tierBounds[CalibrationTierKey(familyID: f, effortTier: UsageEffortTier.fromSlotIndex(row.effortSlot))] ?? familyBounds[f] ?? SpeedEnvelopeBounds.coldStartDefault
                    _ = refreshTurnSpeedIfNeeded(rec: &rec, row: &row, turn: turn, bounds: b, sharedGenCounts: sharedGenCounts)
                }
                if metadataChanged { let cs = slotBuilder.resolveConversation(for: turn, resolver: resolver); row.sessionSlot = cs.sessionSlot; row.subagentSlot = cs.subagentSlot; row.surfaceSlot = cs.surfaceSlot }
                newRecords.append(rec); newRows.append(row); newSourceTurns.append(turn); newIndexByKey[rec.turnKey] = outIdx
                if hasPrevRare, row.hasRareDecimalFallback, let rare = previous.catalogs.rareDecimalsByRecordIndex[idx] { newRareByIdx[outIdx] = rare }
            }
            func emitDelta(_ p: PreparedRecordPair) {
                let outIdx = newRecords.count; newRecords.append(p.record); newRows.append(p.row); if let st = p.sourceTurn { newSourceTurns.append(st) }
                newIndexByKey[p.record.turnKey] = outIdx; if let r = p.rareDecimals { newRareByIdx[outIdx] = r }
            }
            while prevCur < previousCount && deltaCur < deltaPrepared.count {
                let d = deltaPrepared[deltaCur]
                if isRowOrderedBefore(lhsHasTimestamp: d.row.hasTimestamp, lhsTimestampRef: d.row.timestampRef, lhsTurnKey: d.record.turnKey, rhsHasTimestamp: previous.rows[prevCur].hasTimestamp, rhsTimestampRef: previous.rows[prevCur].timestampRef, rhsTurnKey: previous.records[prevCur].turnKey) { emitDelta(d); deltaCur += 1 }
                else { emitSurviving(prevCur); prevCur += 1; advancePrev() }
            }
            while deltaCur < deltaPrepared.count { emitDelta(deltaPrepared[deltaCur]); deltaCur += 1 }
            while prevCur < previousCount { emitSurviving(prevCur); prevCur += 1; advancePrev() }
        }

        let updatedEpochHours: [EpochHourRecord], updatedMat: [MatrixCellAccumulator], updatedDays: [HistoricalDayRecord], updatedTurnCount: Int
        if pureAdditions {
            (updatedEpochHours, updatedMat, updatedDays, updatedTurnCount) = mergingEpochHoursAndHistory(previous: previous.catalogs, slotDays: slotBuilder.days, adding: deltaPrepared)
        } else {
            (updatedEpochHours, updatedMat, updatedDays, updatedTurnCount) = rebuildEpochHoursAndHistory(rows: newRows, days: slotBuilder.days, rareDecimalsByRecordIndex: newRareByIdx, includeEpochHours: true)
        }
        var pricingByFamily = previous.preparedPricingByFamilyID
        for e in deltaEntries { if let p = e.resolution.preparedPricing { pricingByFamily[e.resolution.normalized.canonicalFamilyID] = p } }
        let catalogs = slotBuilder.finalize(calendar: calendar, epochHours: updatedEpochHours, metadataAvailability: .from(summaryCount: conversationMetadata.count), rareDecimalsByRecordIndex: newRareByIdx, allHistoryMatrixCells: updatedMat, allHistoryDays: updatedDays, allHistoryTimestampedTurnCount: updatedTurnCount)
        let nextState = IncrementalIndexState(pricingCatalog: pricingCatalog, sourceTurns: newSourceTurns, modelCache: modelCache, dayKeyCache: dayKeyCache, slotLookups: slotBuilder.exportLookupMaps(), conversationResolver: resolver, sharedGenCounts: sharedGenCounts, familyAnchors: familyAnchors, tierAnchors: tierAnchors, familyBounds: familyBounds, tierBounds: tierBounds)
        return (makePreparedIndex(records: newRecords, recordIndexByKey: newIndexByKey, rows: newRows, catalogs: catalogs, pricingByFamily: pricingByFamily, conversationMetadata: conversationMetadata, incrementalState: nextState, buildQueryAccelerators: true, incrementalReuse: reuseSpec), true)
    }

    private static func rebuildConversationMetadataOnly(previous: UsagePreparedIndex, prevState: IncrementalIndexState, conversationMetadata: [String: UsageConversationMetadata]) -> UsagePreparedIndex {
        let resolver = ConversationTreeResolver(metadata: conversationMetadata)
        var slotBuilder = SlotCatalogBuilder(from: previous.catalogs, lookups: prevState.slotLookups, resetConversationSlots: true)
        var newRows = previous.rows
        for idx in newRows.indices {
            let cs = slotBuilder.resolveConversation(for: prevState.sourceTurns[idx], resolver: resolver)
            newRows[idx].sessionSlot = cs.sessionSlot; newRows[idx].subagentSlot = cs.subagentSlot; newRows[idx].surfaceSlot = cs.surfaceSlot
        }
        let catalogs = slotBuilder.finalize(calendar: previous.catalogs.calendar, epochHours: previous.catalogs.epochHours, metadataAvailability: .from(summaryCount: conversationMetadata.count), rareDecimalsByRecordIndex: previous.catalogs.rareDecimalsByRecordIndex, allHistoryMatrixCells: previous.catalogs.allHistoryMatrixCells, allHistoryDays: previous.catalogs.allHistoryDays, allHistoryTimestampedTurnCount: previous.catalogs.allHistoryTimestampedTurnCount)
        let nextState = IncrementalIndexState(pricingCatalog: prevState.pricingCatalog, sourceTurns: prevState.sourceTurns, modelCache: prevState.modelCache, dayKeyCache: prevState.dayKeyCache, slotLookups: slotBuilder.exportLookupMaps(), conversationResolver: resolver, sharedGenCounts: prevState.sharedGenCounts, familyAnchors: prevState.familyAnchors, tierAnchors: prevState.tierAnchors, familyBounds: prevState.familyBounds, tierBounds: prevState.tierBounds)
        return makePreparedIndex(records: previous.records, recordIndexByKey: previous.recordIndexByKey, rows: newRows, catalogs: catalogs, pricingByFamily: previous.preparedPricingByFamilyID, conversationMetadata: conversationMetadata, incrementalState: nextState, buildQueryAccelerators: true)
    }

    @inline(__always) private static func satAdd(_ dst: inout Int64, _ v: Int64) { dst = UsageTokenLimits.saturatingAdd(dst, v) }

    @inline(__always) private static func appendEpochHour(_ b: inout EpochHourRecord, row: PreparedTurnRow, rare: RareTurnDecimals?) {
        b.requestCount += 1; satAdd(&b.totalTokens, row.totalTokens)
        if row.isPriced { b.pricedRequestCount += 1; if let rare { b.totalCostUSD.addExact(rare.totalUSD) } else { b.totalCostUSD.addPico(row.totalCostPico) } }
        else { b.unpricedRequestCount += 1 }
    }
    @inline(__always) private static func appendHistoricalDay(_ b: inout HistoricalDayRecord, row: PreparedTurnRow, rare: RareTurnDecimals?) {
        b.requestCount += 1; satAdd(&b.totalTokens, row.totalTokens)
        if row.isPriced { b.pricedRequestCount += 1; if let rare { b.totalCostUSD.addExact(rare.totalUSD) } else { b.totalCostUSD.addPico(row.totalCostPico) } }
        else { b.unpricedRequestCount += 1 }
    }

    private static func mergingEpochHoursAndHistory(previous: SlotCatalogs, slotDays: [DaySlotInfo], adding deltaPairs: [PreparedRecordPair]) -> (epochHours: [EpochHourRecord], matrixCells: [MatrixCellAccumulator], days: [HistoricalDayRecord], timestampedCount: Int) {
        var epochHours = previous.epochHours, matrixCells = previous.allHistoryMatrixCells, historyDays = previous.allHistoryDays, timestampedCount = previous.allHistoryTimestampedTurnCount
        for pair in deltaPairs where pair.row.hasTimestamp {
            let row = pair.row, rare = pair.rareDecimals; timestampedCount += 1
            let hIdx = row.hourEpochIndex
            var lo = 0, hi = epochHours.count
            while lo < hi { let m = lo + (hi - lo) / 2; if epochHours[m].hourEpochIndex < hIdx { lo = m + 1 } else { hi = m } }
            if lo < epochHours.count && epochHours[lo].hourEpochIndex == hIdx {
                appendEpochHour(&epochHours[lo], row: row, rare: rare)
            } else {
                var rec = EpochHourRecord(hourEpochIndex: hIdx, requestCount: 0, pricedRequestCount: 0, unpricedRequestCount: 0, totalTokens: 0, totalCostUSD: FastDecimalSum())
                appendEpochHour(&rec, row: row, rare: rare); epochHours.insert(rec, at: lo)
            }
            if row.localWeekdayMon0 < 7 && row.localHour < 24 { matrixCells[Int(row.localWeekdayMon0) * 24 + Int(row.localHour)].appendRow(row, rare: rare) }
            let dSlot = Int(row.daySlot)
            if dSlot >= 0 && dSlot < slotDays.count {
                let info = slotDays[dSlot], targetCivil = info.civilDayNumber
                var dLo = 0, dHi = historyDays.count
                while dLo < dHi { let m = dLo + (dHi - dLo) / 2; if historyDays[m].civilDayNumber < targetCivil { dLo = m + 1 } else { dHi = m } }
                if dLo < historyDays.count && historyDays[dLo].civilDayNumber == targetCivil {
                    appendHistoricalDay(&historyDays[dLo], row: row, rare: rare)
                } else {
                    var hd = HistoricalDayRecord(dayKey: info.dayKey, dayStart: info.dayStart, civilDayNumber: targetCivil, requestCount: 0, pricedRequestCount: 0, unpricedRequestCount: 0, totalTokens: 0, totalCostUSD: FastDecimalSum())
                    appendHistoricalDay(&hd, row: row, rare: rare); historyDays.insert(hd, at: dLo)
                }
            }
        }
        return (epochHours, matrixCells, historyDays, timestampedCount)
    }

    private static func rebuildEpochHoursAndHistory(rows: [PreparedTurnRow], days: [DaySlotInfo], rareDecimalsByRecordIndex: [Int: RareTurnDecimals], includeEpochHours: Bool) -> (epochHours: [EpochHourRecord], matrixCells: [MatrixCellAccumulator], days: [HistoricalDayRecord], timestampedCount: Int) {
        var matrixCells = [MatrixCellAccumulator](repeating: MatrixCellAccumulator(), count: 168)
        var dayLocalMap = [Int](repeating: -1, count: days.count), historyDays: [HistoricalDayRecord] = []; historyDays.reserveCapacity(min(days.count, 256))
        var hourEpochs: [EpochHourRecord] = [], hourLocByEpoch: [Int64: Int] = [:], lastHourEpoch: Int64 = Int64.min, lastHourLoc = -1
        if includeEpochHours { hourEpochs.reserveCapacity(min(rows.count, 1_536)); hourLocByEpoch.reserveCapacity(min(rows.count, 1_536)) }
        var timestampedCount = 0
        for idx in rows.indices {
            let row = rows[idx]; guard row.hasTimestamp else { break }; timestampedCount += 1
            let rare = row.hasRareDecimalFallback ? rareDecimalsByRecordIndex[idx] : nil
            if includeEpochHours {
                let hIdx = row.hourEpochIndex
                if lastHourLoc >= 0 && lastHourEpoch == hIdx {
                    appendEpochHour(&hourEpochs[lastHourLoc], row: row, rare: rare)
                } else if let exLoc = hourLocByEpoch[hIdx] {
                    lastHourEpoch = hIdx; lastHourLoc = exLoc; appendEpochHour(&hourEpochs[exLoc], row: row, rare: rare)
                } else {
                    let loc = hourEpochs.count; hourLocByEpoch[hIdx] = loc; lastHourEpoch = hIdx; lastHourLoc = loc
                    hourEpochs.append(EpochHourRecord(hourEpochIndex: hIdx, requestCount: 0, pricedRequestCount: 0, unpricedRequestCount: 0, totalTokens: 0, totalCostUSD: FastDecimalSum()))
                    appendEpochHour(&hourEpochs[loc], row: row, rare: rare)
                }
            }
            if row.localWeekdayMon0 < 7 && row.localHour < 24 { matrixCells[Int(row.localWeekdayMon0) * 24 + Int(row.localHour)].appendRow(row, rare: rare) }
            let dSlot = Int(row.daySlot)
            if dSlot >= 0 && dSlot < days.count {
                var loc = dayLocalMap[dSlot]
                if loc < 0 { loc = historyDays.count; dayLocalMap[dSlot] = loc; let info = days[dSlot]; historyDays.append(HistoricalDayRecord(dayKey: info.dayKey, dayStart: info.dayStart, civilDayNumber: info.civilDayNumber, requestCount: 0, pricedRequestCount: 0, unpricedRequestCount: 0, totalTokens: 0, totalCostUSD: FastDecimalSum())) }
                appendHistoricalDay(&historyDays[loc], row: row, rare: rare)
            }
        }
        historyDays.sort { $0.civilDayNumber < $1.civilDayNumber }
        if includeEpochHours { hourEpochs.sort { $0.hourEpochIndex < $1.hourEpochIndex } }
        return (hourEpochs, matrixCells, historyDays, timestampedCount)
    }

    public static func aggregate(turns: [RawUsageTurn], catalog: PricingCatalog, timeRange: UsageTimeRange, now: Date = Date(), calendar: Calendar = .current, conversationMetadata: [String: UsageConversationMetadata] = [:]) -> UsageAggregateSnapshot {
        buildPreparedIndex(turns: turns, catalog: catalog, calendar: calendar, assumeDeduplicated: false, conversationMetadata: conversationMetadata, captureIncrementalState: false, buildQueryAccelerators: false).aggregate(timeRange: timeRange, now: now)
    }
    public static func aggregate(turns: [RawUsageTurn], catalog: PricingCatalog, selection: UsageTimeWindowSelection, now: Date = Date(), calendar: Calendar = .current, conversationMetadata: [String: UsageConversationMetadata] = [:]) -> UsageAggregateSnapshot {
        buildPreparedIndex(turns: turns, catalog: catalog, calendar: calendar, assumeDeduplicated: false, conversationMetadata: conversationMetadata, captureIncrementalState: false, buildQueryAccelerators: false).aggregate(selection: selection, now: now, calendar: calendar)
    }

    internal struct RareTurnDecimals: Sendable {
        let totalUSD, inputUSD, outputUSD, cacheReadUSD, cacheWriteUSD, cacheNetSavingsUSD, longContextSurchargeUSD: Decimal
    }
    internal struct ModelSlotInfo: Sendable { let canonicalFamilyID, defaultDisplayName: String; let defaultProviderID: String?; let supportsCaching: Bool }
    internal struct DaySlotInfo: Sendable { let dayKey: String; let dayStart: Date; let civilDayNumber: Int64 }
    internal struct EpochHourRecord: Sendable {
        let hourEpochIndex: Int64
        var requestCount, pricedRequestCount, unpricedRequestCount: Int; var totalTokens: Int64; var totalCostUSD: FastDecimalSum
    }
    internal struct HistoricalDayRecord: Sendable {
        let dayKey: String; let dayStart: Date; let civilDayNumber: Int64
        var requestCount, pricedRequestCount, unpricedRequestCount: Int; var totalTokens: Int64; var totalCostUSD: FastDecimalSum
    }
    internal struct HourSlotInfo: Sendable { let hourKey: String; let hourStart: Date; let hourOfDay: Int }
    internal struct WorkspaceSlotInfo: Sendable { let workspaceID, displayName: String; let canonicalPath: String?; let isUnassigned: Bool }
    internal struct SessionSlotInfo: Sendable { let rootConversationID, title: String; let workspaceSlot: Int32; let metaClientSurface: UsageClientSurface }
    internal struct SubagentSlotInfo: Sendable { let conversationID, agentName: String; let nestingDepth: Int; let sessionSlot: Int32 }
    internal struct BaseWeekdayHourPairs: Sendable {
        let cells: [UsageWeekdayHourPairCell]; let peakPairID: String?; let maxPairTokens: Int64; let maxPairCostUSD: Decimal
        static let empty = UsageAggregator.buildBaseWeekdayHourPairs(matrixCells: [MatrixCellAccumulator](repeating: MatrixCellAccumulator(), count: 168))
    }

    internal struct SlotCatalogs: Sendable {
        let models: [ModelSlotInfo]; let days: [DaySlotInfo]; let hours: [HourSlotInfo]
        let workspaces: [WorkspaceSlotInfo]; let sessions: [SessionSlotInfo]; let subagents: [SubagentSlotInfo]
        let displayNames, providerIDs: [String]; let calendar: Calendar; let epochHours: [EpochHourRecord]
        let metadataAvailability: UsageMetadataAvailability; let rareDecimalsByRecordIndex: [Int: RareTurnDecimals]
        let allHistoryMatrixCells: [MatrixCellAccumulator]; let allHistoryDays: [HistoricalDayRecord]
        let allHistoryTimestampedTurnCount: Int; let baseWeekdayHourPairs: BaseWeekdayHourPairs
        static let empty = SlotCatalogs(
            models: [], days: [], hours: [], workspaces: [], sessions: [], subagents: [], displayNames: [], providerIDs: [],
            calendar: .current, epochHours: [], metadataAvailability: .unavailable, rareDecimalsByRecordIndex: [:],
            allHistoryMatrixCells: [MatrixCellAccumulator](repeating: MatrixCellAccumulator(), count: 168),
            allHistoryDays: [], allHistoryTimestampedTurnCount: 0, baseWeekdayHourPairs: .empty
        )
    }

    internal struct SlotCatalogLookupMaps: Sendable {
        let modelSlotByFamilyID, daySlotByKey, hourSlotByKey, workspaceSlotByID, sessionSlotByRootID, subagentSlotByConvID, displayNameSlotByString, providerSlotByString: [String: Int32]
    }
    internal enum SharedGenerationKey: Hashable, Sendable {
        case byGenIndex(conversationID: String, generationIndex: Int), byResponseID(conversationID: String, responseID: String)
    }
    internal struct TimedRateSample: Sendable { let timestampRef, rate: Double }
    internal struct AnchorPoolState: Sendable {
        var tier1: [TimedRateSample] = [], tier2: [TimedRateSample] = [], tier3: [TimedRateSample] = []
        @inline(__always) mutating func append(timestampRef: Double, rate: Double, output: Int64, streamingMs: Int64) {
            let s = TimedRateSample(timestampRef: timestampRef, rate: rate)
            if output >= UsageAggregator.adaptiveEnvelopeTier1MinOutputTokens && streamingMs >= UsageAggregator.adaptiveEnvelopeTier1MinStreamingMs { tier1.append(s) }
            else if output >= UsageAggregator.adaptiveEnvelopeTier2MinOutputTokens && streamingMs >= UsageAggregator.adaptiveEnvelopeTier2MinStreamingMs { if tier1.count < UsageAggregator.adaptiveEnvelopeMinAnchorSamples { tier2.append(s) } }
            else if rate <= UsageAggregator.maximumPlausibleStepTokensPerSecond && tier1.count + tier2.count < UsageAggregator.adaptiveEnvelopeMinAnchorSamples { tier3.append(s) }
        }
    }
    internal struct CalibrationTierKey: Hashable, Sendable { let familyID: String; let effortTier: UsageEffortTier }
    internal struct SpeedEnvelopeBounds: Equatable, Sendable {
        let lowerDecodeTPS, upperDecodeTPS: Double
        static let coldStartDefault = SpeedEnvelopeBounds(lowerDecodeTPS: UsageAggregator.minimumPlausibleDecodeTPS, upperDecodeTPS: UsageAggregator.maximumPlausibleStepTokensPerSecond)
    }
    internal struct IncrementalIndexState: Sendable {
        let pricingCatalog: PricingCatalog; let sourceTurns: [RawUsageTurn]
        let modelCache: [ModelLookupCacheKey: CachedModelResolution]; let dayKeyCache: DayKeyCache
        let slotLookups: SlotCatalogLookupMaps; let conversationResolver: ConversationTreeResolver
        let sharedGenCounts: [SharedGenerationKey: Int]; let familyAnchors: [String: AnchorPoolState]
        let tierAnchors: [CalibrationTierKey: AnchorPoolState]; let familyBounds: [String: SpeedEnvelopeBounds]; let tierBounds: [CalibrationTierKey: SpeedEnvelopeBounds]
    }

    internal struct SlotTable<Key: Hashable & Sendable, Info: Sendable>: Sendable {
        var items: [Info] = [], slotByKey: [Key: Int32] = [:]; private var lastKey: Key? = nil; private var lastSlot: Int32 = -1
        init() {}
        init(items: [Info], slotByKey: [Key: Int32]) { self.items = items; self.slotByKey = slotByKey }
        @inline(__always) mutating func intern(_ key: Key, makeInfo: () -> Info) -> Int32 {
            if lastSlot >= 0, let lk = lastKey, lk == key { return lastSlot }
            if let ex = slotByKey[key] { lastKey = key; lastSlot = ex; return ex }
            let slot = Int32(items.count); items.append(makeInfo()); slotByKey[key] = slot; lastKey = key; lastSlot = slot; return slot
        }
    }

    private struct SlotCatalogBuilder {
        struct ConstantModelSlots { let modelSlot, reqDispSlot, resDispSlot, resProvSlot: Int32 }
        var modelTable = SlotTable<String, ModelSlotInfo>(), dayTable = SlotTable<String, DaySlotInfo>(), hourTable = SlotTable<String, HourSlotInfo>()
        var workspaceTable = SlotTable<String, WorkspaceSlotInfo>(), sessionTable = SlotTable<String, SessionSlotInfo>(), subagentTable = SlotTable<String, SubagentSlotInfo>()
        var displayNameTable = SlotTable<String, String>(), providerTable = SlotTable<String, String>()
        private var convSlotCache: [String: (sessionSlot: Int32, subagentSlot: Int32, defaultSurfaceSlot: UInt8)] = [:]
        private var lastConvID = ""; private var hasLastConv = false
        private var lastConvSlots: (sessionSlot: Int32, subagentSlot: Int32, defaultSurfaceSlot: UInt8) = (-1, -1, 4)
        private var modelSlotCache: [ObjectIdentifier: ConstantModelSlots] = [:]
        private var lastModelObj: ObjectIdentifier? = nil
        private var lastModelSlots = ConstantModelSlots(modelSlot: -1, reqDispSlot: -1, resDispSlot: -1, resProvSlot: -1)
        var models: [ModelSlotInfo] { modelTable.items }; var days: [DaySlotInfo] { dayTable.items }
        init() {}
        init(from catalogs: SlotCatalogs, lookups: SlotCatalogLookupMaps, resetConversationSlots: Bool) {
            modelTable = SlotTable(items: catalogs.models, slotByKey: lookups.modelSlotByFamilyID)
            dayTable = SlotTable(items: catalogs.days, slotByKey: lookups.daySlotByKey); hourTable = SlotTable(items: catalogs.hours, slotByKey: lookups.hourSlotByKey)
            displayNameTable = SlotTable(items: catalogs.displayNames, slotByKey: lookups.displayNameSlotByString); providerTable = SlotTable(items: catalogs.providerIDs, slotByKey: lookups.providerSlotByString)
            if !resetConversationSlots {
                workspaceTable = SlotTable(items: catalogs.workspaces, slotByKey: lookups.workspaceSlotByID)
                sessionTable = SlotTable(items: catalogs.sessions, slotByKey: lookups.sessionSlotByRootID); subagentTable = SlotTable(items: catalogs.subagents, slotByKey: lookups.subagentSlotByConvID)
            }
        }
        func exportLookupMaps() -> SlotCatalogLookupMaps {
            SlotCatalogLookupMaps(modelSlotByFamilyID: modelTable.slotByKey, daySlotByKey: dayTable.slotByKey, hourSlotByKey: hourTable.slotByKey, workspaceSlotByID: workspaceTable.slotByKey, sessionSlotByRootID: sessionTable.slotByKey, subagentSlotByConvID: subagentTable.slotByKey, displayNameSlotByString: displayNameTable.slotByKey, providerSlotByString: providerTable.slotByKey)
        }
        @inline(__always) mutating func internModel(familyID: String, defaultDisplayName: String, defaultProviderID: String?, supportsCaching: Bool) -> Int32 {
            modelTable.intern(familyID) { ModelSlotInfo(canonicalFamilyID: familyID, defaultDisplayName: defaultDisplayName, defaultProviderID: defaultProviderID, supportsCaching: supportsCaching) }
        }
        @inline(__always) mutating func internDay(key: String, start: Date, civilDayNumber: Int64) -> Int32 { dayTable.intern(key) { DaySlotInfo(dayKey: key, dayStart: start, civilDayNumber: civilDayNumber) } }
        @inline(__always) mutating func internHour(key: String, start: Date, hourOfDay: Int) -> Int32 { hourTable.intern(key) { HourSlotInfo(hourKey: key, hourStart: start, hourOfDay: hourOfDay) } }
        @inline(__always) mutating func internSession(rootConversationID: String, resolver: ConversationTreeResolver) -> Int32 {
            sessionTable.intern(rootConversationID) {
                let s = resolver.staticRootInfo(for: rootConversationID)
                let wsSlot = workspaceTable.intern(s.workspaceID) { WorkspaceSlotInfo(workspaceID: s.workspaceID, displayName: s.workspaceDisplayName, canonicalPath: s.workspaceCanonicalPath, isUnassigned: s.isUnassigned) }
                return SessionSlotInfo(rootConversationID: rootConversationID, title: s.title, workspaceSlot: wsSlot, metaClientSurface: s.metaClientSurface)
            }
        }
        @inline(__always) mutating func internSubagent(conversationID: String, agentName: String, nestingDepth: Int, sessionSlot: Int32) -> Int32 {
            subagentTable.intern(conversationID) { SubagentSlotInfo(conversationID: conversationID, agentName: agentName, nestingDepth: nestingDepth, sessionSlot: sessionSlot) }
        }
        @inline(__always) mutating func internDisplayName(_ v: String) -> Int32 { displayNameTable.intern(v) { v } }
        @inline(__always) mutating func internProviderID(_ v: String) -> Int32 { providerTable.intern(v) { v } }

        @inline(__always) mutating func resolveConversation(for turn: RawUsageTurn, resolver: ConversationTreeResolver) -> (sessionSlot: Int32, subagentSlot: Int32, surfaceSlot: UInt8) {
            let cID = turn.conversationID, base: (sessionSlot: Int32, subagentSlot: Int32, defaultSurfaceSlot: UInt8)
            if hasLastConv && lastConvID == cID { base = lastConvSlots }
            else if let ex = convSlotCache[cID] { lastConvID = cID; hasLastConv = true; lastConvSlots = ex; base = ex }
            else {
                let rc = resolver.resolveConversation(cID), sSlot = internSession(rootConversationID: rc.rootConversationID, resolver: resolver)
                let subSlot: Int32 = cID != rc.rootConversationID ? internSubagent(conversationID: cID, agentName: rc.subagentName ?? UsageAggregator.fallbackSubagentName(for: cID), nestingDepth: max(1, rc.effectiveDepth), sessionSlot: sSlot) : -1
                let created = (sSlot, subSlot, UsageAggregator.surfaceSlotIndex(for: resolver.clientSurface(for: cID, rootConversationID: rc.rootConversationID)))
                convSlotCache[cID] = created; lastConvID = cID; hasLastConv = true; lastConvSlots = created; base = created
            }
            if let ts = turn.clientSurface, ts != .unknown { return (base.sessionSlot, base.subagentSlot, UsageAggregator.surfaceSlotIndex(for: ts)) }
            return (base.sessionSlot, base.subagentSlot, base.defaultSurfaceSlot)
        }

        @inline(__always) mutating func resolveConstantModelSlots(res: CachedModelResolution, dispName: String, resolvedDisplay: String?, matchedProviderID: String?) -> ConstantModelSlots {
            let oid = ObjectIdentifier(res); if lastModelObj == oid { return lastModelSlots }
            if let ex = modelSlotCache[oid] { lastModelObj = oid; lastModelSlots = ex; return ex }
            let created = ConstantModelSlots(
                modelSlot: internModel(familyID: res.normalized.canonicalFamilyID, defaultDisplayName: res.defaultDisplayName, defaultProviderID: res.defaultProviderID, supportsCaching: res.supportsCaching),
                reqDispSlot: internDisplayName(dispName), resDispSlot: resolvedDisplay.map { internDisplayName($0) } ?? -1, resProvSlot: matchedProviderID.map { internProviderID($0) } ?? -1
            )
            modelSlotCache[oid] = created; lastModelObj = oid; lastModelSlots = created; return created
        }

        func finalize(calendar: Calendar, epochHours: [EpochHourRecord], metadataAvailability: UsageMetadataAvailability, rareDecimalsByRecordIndex: [Int: RareTurnDecimals], allHistoryMatrixCells: [MatrixCellAccumulator], allHistoryDays: [HistoricalDayRecord], allHistoryTimestampedTurnCount: Int) -> SlotCatalogs {
            SlotCatalogs(models: modelTable.items, days: dayTable.items, hours: hourTable.items, workspaces: workspaceTable.items, sessions: sessionTable.items, subagents: subagentTable.items, displayNames: displayNameTable.items, providerIDs: providerTable.items, calendar: calendar, epochHours: epochHours, metadataAvailability: metadataAvailability, rareDecimalsByRecordIndex: rareDecimalsByRecordIndex, allHistoryMatrixCells: allHistoryMatrixCells, allHistoryDays: allHistoryDays, allHistoryTimestampedTurnCount: allHistoryTimestampedTurnCount, baseWeekdayHourPairs: UsageAggregator.buildBaseWeekdayHourPairs(matrixCells: allHistoryMatrixCells))
        }
    }

    private struct PreparedRecordPair { let record: UsageRequestRecord; let row: PreparedTurnRow; let rareDecimals: RareTurnDecimals?; let sourceTurn: RawUsageTurn? }
    private struct TimeIndexSortKey { let timestamp: Double; let pos, turnIdx: Int32; let hasTimestamp: Bool }

    @inline(__always) private static func isRowOrderedBefore(lhsHasTimestamp: Bool, lhsTimestampRef: Double, lhsTurnKey: TurnKey, rhsHasTimestamp: Bool, rhsTimestampRef: Double, rhsTurnKey: TurnKey) -> Bool {
        if lhsHasTimestamp != rhsHasTimestamp { return lhsHasTimestamp }
        if lhsHasTimestamp && lhsTimestampRef != rhsTimestampRef { return lhsTimestampRef > rhsTimestampRef }
        return lhsTurnKey > rhsTurnKey
    }

    @inline(__always) private static func sharedGenKey(for turn: RawUsageTurn) -> SharedGenerationKey? {
        guard turn.hasNativeTiming else { return nil }
        if let g = turn.generationIndex { return .byGenIndex(conversationID: turn.conversationID, generationIndex: g) }
        if let r = turn.responseID, !r.isEmpty { return .byResponseID(conversationID: turn.conversationID, responseID: r) }
        return nil
    }

    @inline(__always) private static func appendAnchorIfEligible(turn: RawUsageTurn, familyID: String, effortTier: UsageEffortTier, sharedGenCounts: [SharedGenerationKey: Int], familyAnchors: inout [String: AnchorPoolState], tierAnchors: inout [CalibrationTierKey: AnchorPoolState]) {
        guard !turn.isEmptyUsage, turn.hasNativeTiming else { return }
        if let key = sharedGenKey(for: turn), (sharedGenCounts[key] ?? 0) >= 2 { return }
        guard let ms = turn.streamingMs, ms >= adaptiveEnvelopeTier3MinStreamingMs, ms <= maximumSingleStepStreamingMs else { return }
        let output = UsageTokenLimits.clampField(turn.outputTokens); guard output >= adaptiveEnvelopeTier3MinOutputTokens else { return }
        let rate = Double(output - 1) / (Double(ms) / 1_000.0); guard rate.isFinite, rate >= minimumPlausibleDecodeTPS, rate <= absolutePhysicalMaxDecodeTPS else { return }
        let tsRef = turn.timestamp?.timeIntervalSinceReferenceDate ?? -.infinity
        familyAnchors[familyID, default: AnchorPoolState()].append(timestampRef: tsRef, rate: rate, output: output, streamingMs: ms)
        tierAnchors[CalibrationTierKey(familyID: familyID, effortTier: effortTier), default: AnchorPoolState()].append(timestampRef: tsRef, rate: rate, output: output, streamingMs: ms)
    }

    private static func computeBounds(from state: AnchorPoolState) -> SpeedEnvelopeBounds? {
        let pool: [TimedRateSample], minM: Double, sigF: Double, hardCap: Double
        if state.tier1.count >= adaptiveEnvelopeMinAnchorSamples { pool = state.tier1; minM = adaptiveEnvelopeMinMultiplier; sigF = adaptiveEnvelopeSigmaFactor; hardCap = absolutePhysicalMaxDecodeTPS }
        else if state.tier1.count + state.tier2.count >= adaptiveEnvelopeMinAnchorSamples { pool = state.tier1 + state.tier2; minM = adaptiveEnvelopeMinMultiplier; sigF = adaptiveEnvelopeSigmaFactor; hardCap = absolutePhysicalMaxDecodeTPS }
        else { guard state.tier1.count + state.tier2.count + state.tier3.count >= adaptiveEnvelopeMinAnchorSamples else { return nil }; pool = state.tier1 + state.tier2 + state.tier3; minM = adaptiveEnvelopeFallbackMinMultiplier; sigF = adaptiveEnvelopeFallbackSigmaFactor; hardCap = maximumPlausibleStepTokensPerSecond }
        var work = pool; if work.count > adaptiveEnvelopeRollingWindowSize { work.sort { $0.timestampRef != $1.timestampRef ? $0.timestampRef > $1.timestampRef : $0.rate > $1.rate }; work.removeSubrange(adaptiveEnvelopeRollingWindowSize..<work.count) }
        var rates = work.map(\.rate); guard let med = exactMedianInPlace(&rates), med > 0 else { return nil }
        for i in rates.indices { rates[i] = abs(rates[i] - med) }; let sigma = 1.4826 * (exactMedianInPlace(&rates) ?? 0.0)
        let upper = min(hardCap, max(minM * med, med + sigF * sigma)), lower = max(minimumPlausibleDecodeTPS, min(adaptiveEnvelopeLowerMultiplier * med, med - adaptiveEnvelopeLowerSigmaFactor * sigma))
        return (upper.isFinite && upper > lower) ? SpeedEnvelopeBounds(lowerDecodeTPS: lower, upperDecodeTPS: upper) : nil
    }

    private struct TurnSpeedEvaluation {
        let qualifiedE2EDurationMs, qualifiedStreamingMs: Int64?; let stepE2ETPS, stepDecodeTPS: Double?
        let estSpeedExclusion, speedExclusion: UsageSpeedExclusionReason?; let speedMeasurementKind: UsageSpeedMeasurementKind
    }

    private static func evaluateTurnSpeed(hasNativeTiming: Bool, output: Int64, validStreamingMs: Int64?, stepTotalDurationMs: Int64?, lowerDecodeTPS: Double, upperDecodeTPS: Double, isSharedGenerationTiming: Bool) -> TurnSpeedEvaluation {
        var qE2E: Int64? = nil, e2eTPS: Double? = nil, e2eExcl: UsageSpeedExclusionReason? = nil, qStream: Int64? = nil, decTPS: Double? = nil, decExcl: UsageSpeedExclusionReason? = nil
        if !hasNativeTiming { e2eExcl = .noNativeTiming; decExcl = .noNativeTiming }
        else if isSharedGenerationTiming { e2eExcl = .sharedGenerationTiming; decExcl = .sharedGenerationTiming }
        else {
            if output < 1 { e2eExcl = .tooFewOutputTokens } else if let tot = stepTotalDurationMs, tot > 0, case let c = Double(output) / (Double(tot) / 1_000.0), c.isFinite, c > 0 { qE2E = tot; e2eTPS = c } else { e2eExcl = .missingTimingComponent }
            if output < minimumSpeedOutputTokens { decExcl = .tooFewOutputTokens }
            else if let ms = validStreamingMs {
                if ms > maximumSingleStepStreamingMs { decExcl = .stalledDuration } else if ms < minimumSpeedStreamingMs { decExcl = .tooShortStreamingDuration }
                else { let c = Double(output - 1) / (Double(ms) / 1_000.0); if !c.isFinite || c <= 0 { decExcl = .missingTimingComponent } else if c < lowerDecodeTPS { decExcl = .stalledDuration } else if c <= upperDecodeTPS { qStream = ms; decTPS = c } else { decExcl = .implausibleBurstSpike } }
            } else { decExcl = .missingTimingComponent }
        }
        return TurnSpeedEvaluation(qualifiedE2EDurationMs: qE2E, qualifiedStreamingMs: qStream, stepE2ETPS: e2eTPS, stepDecodeTPS: decTPS, estSpeedExclusion: e2eExcl, speedExclusion: decExcl, speedMeasurementKind: decTPS != nil ? .exactDecode : (e2eTPS != nil ? .bufferedE2E : .unmeasured))
    }

    private static func updatingSpeed(on r: UsageRequestRecord, with e: TurnSpeedEvaluation) -> UsageRequestRecord {
        UsageRequestRecord(turnKey: r.turnKey, timestamp: r.timestamp, canonicalFamilyID: r.canonicalFamilyID, displayName: r.displayName, rawModelID: r.rawModelID, displayModelID: r.displayModelID, inputTokens: r.inputTokens, outputTokens: r.outputTokens, thinkingTokens: r.thinkingTokens, cacheReadTokens: r.cacheReadTokens, cacheWrite5mTokens: r.cacheWrite5mTokens, cacheWrite1hTokens: r.cacheWrite1hTokens, totalPromptTokens: r.totalPromptTokens, totalTokens: r.totalTokens, cacheHitRate: r.cacheHitRate, ttftMs: r.ttftMs, streamingMs: r.streamingMs, totalDurationMs: r.totalDurationMs, decodeTokensPerSecond: e.stepDecodeTPS, e2eTokensPerSecond: e.stepE2ETPS, estimatedTokensPerSecond: e.stepE2ETPS, estimatedSpeedExclusionReason: e.estSpeedExclusion, speedExclusionReason: e.speedExclusion, speedMeasurementKind: e.speedMeasurementKind, costBreakdown: r.costBreakdown, source: r.source, responseID: r.responseID, clientSurface: r.clientSurface, effortTier: r.effortTier)
    }

    @inline(__always) private static func refreshTurnSpeedIfNeeded(rec: inout UsageRequestRecord, row: inout PreparedTurnRow, turn: RawUsageTurn, bounds: SpeedEnvelopeBounds, sharedGenCounts: [SharedGenerationKey: Int]) -> (changed: Bool, oldQS: Int64, oldQE: Int64) {
        let sg = sharedGenKey(for: turn), isShared = (sg != nil) && ((sharedGenCounts[sg!] ?? 0) >= 2)
        let eval = evaluateTurnSpeed(hasNativeTiming: turn.hasNativeTiming, output: row.outputTokens, validStreamingMs: rec.streamingMs, stepTotalDurationMs: rec.totalDurationMs, lowerDecodeTPS: bounds.lowerDecodeTPS, upperDecodeTPS: bounds.upperDecodeTPS, isSharedGenerationTiming: isShared)
        let qs = eval.qualifiedStreamingMs ?? -1, qe = eval.qualifiedE2EDurationMs ?? -1
        guard rec.decodeTokensPerSecond != eval.stepDecodeTPS || rec.e2eTokensPerSecond != eval.stepE2ETPS || rec.estimatedSpeedExclusionReason != eval.estSpeedExclusion || rec.speedExclusionReason != eval.speedExclusion || rec.speedMeasurementKind != eval.speedMeasurementKind || row.qualifiedStreamingMs != qs || row.qualifiedE2EDurationMs != qe else { return (false, row.qualifiedStreamingMs, row.qualifiedE2EDurationMs) }
        let oldQS = row.qualifiedStreamingMs, oldQE = row.qualifiedE2EDurationMs; rec = updatingSpeed(on: rec, with: eval); row.qualifiedStreamingMs = qs; row.qualifiedE2EDurationMs = qe
        return (true, oldQS, oldQE)
    }

    private static func resolveCachedModel(rawModelID: String, displayLabel: String?, catalog: PricingCatalog, modelCache: inout [ModelLookupCacheKey: CachedModelResolution]) -> CachedModelResolution {
        let key = ModelLookupCacheKey(rawModelID: rawModelID, displayLabel: displayLabel); if let ex = modelCache[key] { return ex }
        let norm = ModelIDNormalizer.normalize(rawModelID: rawModelID, displayLabel: displayLabel), prepared = catalog.preparePricing(for: norm)
        let trimmed = displayLabel?.trimmingCharacters(in: .whitespacesAndNewlines)
        let defaultDisplay = norm.canonicalDisplayName ?? ((trimmed?.isEmpty == false) ? trimmed : nil) ?? ModelIDNormalizer.displayName(for: norm.canonicalFamilyID)
        let created = CachedModelResolution(normalized: norm, preparedPricing: prepared, defaultDisplayName: defaultDisplay, displayModelID: resolveDisplayModelID(rawModelID: rawModelID, displayLabel: displayLabel, canonicalFamilyID: norm.canonicalFamilyID), supportsCaching: ModelIDNormalizer.supportsContextCaching(canonicalFamilyID: norm.canonicalFamilyID), effortTier: ModelIDNormalizer.extractEffortTier(rawModelID: rawModelID, displayLabel: displayLabel))
        modelCache[key] = created; return created
    }

    private static func prepareTurn(
        _ turn: RawUsageTurn, resolution res: CachedModelResolution, conversationResolver: ConversationTreeResolver,
        dayKeyCache: inout DayKeyCache, slotBuilder: inout SlotCatalogBuilder,
        lowerDecodeTPS: Double, upperDecodeTPS: Double, isSharedGenerationTiming: Bool, keepSourceTurn: Bool = true
    ) -> PreparedRecordPair {
        let familyID = res.normalized.canonicalFamilyID
        let input = UsageTokenLimits.clampField(turn.inputTokens), output = UsageTokenLimits.clampField(turn.outputTokens)
        let thinkingClamped: Int64? = turn.thinkingTokens != nil ? UsageTokenLimits.clampField(turn.thinkingTokens!) : nil
        let cacheRead = UsageTokenLimits.clampField(turn.cacheReadTokens), cacheWrite5m = UsageTokenLimits.clampField(turn.cacheWriteTokens), cacheWrite1h = UsageTokenLimits.clampField(turn.cacheWrite1hTokens)
        let turnPrompt = UsageTokenLimits.saturatingAdd(UsageTokenLimits.saturatingAdd(input, cacheRead), UsageTokenLimits.saturatingAdd(cacheWrite5m, cacheWrite1h))
        let turnTotal = UsageTokenLimits.saturatingAdd(turnPrompt, output)
        let cc: TurnCostComputation, dispName: String, resolvedDisplay: String?, matchedProvider: String?
        if let pp = res.preparedPricing {
            let schedIdx = res.scheduleIndex(for: turn.timestamp)
            cc = computeTurnCost(input: input, output: output, cacheRead: cacheRead, cacheWrite5m: cacheWrite5m, cacheWrite1h: cacheWrite1h, totalPrompt: turnPrompt, resolution: res, scheduleIndex: schedIdx)
            if schedIdx < 0 {
                dispName = res.defaultRecordDisplayName; resolvedDisplay = res.defaultResolvedDisplay; matchedProvider = res.defaultMatchedProviderID
            } else {
                let r = pp.preparedSchedules[schedIdx].outcome.resolved, rd = r.displayName
                dispName = rd ?? res.defaultDisplayName; resolvedDisplay = (rd?.isEmpty == false) ? rd : nil; matchedProvider = r.matchedProviderID
            }
        } else {
            cc = .unpriced; dispName = res.defaultDisplayName; resolvedDisplay = nil; matchedProvider = nil
        }
        let cb = cc.breakdown, validTTFT: Int64? = (turn.hasNativeTiming && (turn.ttftMs ?? -1) >= 0) ? turn.ttftMs : nil
        let validStream: Int64? = (turn.hasNativeTiming && (turn.streamingMs ?? -1) >= 0) ? turn.streamingMs : nil
        let stepDur: Int64? = (validTTFT != nil && validStream != nil) ? UsageTokenLimits.saturatingAdd(validTTFT!, validStream!) : nil
        let sp = evaluateTurnSpeed(hasNativeTiming: turn.hasNativeTiming, output: output, validStreamingMs: validStream, stepTotalDurationMs: stepDur, lowerDecodeTPS: lowerDecodeTPS, upperDecodeTPS: upperDecodeTPS, isSharedGenerationTiming: isSharedGenerationTiming)
        let hitRate: Double? = ((res.supportsCaching || cacheRead > 0 || cacheWrite5m > 0 || cacheWrite1h > 0 || turn.hasExplicitCacheFields) && turnPrompt > 0) ? Double(cacheRead) / Double(turnPrompt) : nil
        let record = UsageRequestRecord(turnKey: turn.turnKey, timestamp: turn.timestamp, canonicalFamilyID: familyID, displayName: dispName, rawModelID: turn.rawModelID, displayModelID: res.displayModelID, inputTokens: input, outputTokens: output, thinkingTokens: thinkingClamped, cacheReadTokens: cacheRead, cacheWrite5mTokens: cacheWrite5m, cacheWrite1hTokens: cacheWrite1h, totalPromptTokens: turnPrompt, totalTokens: turnTotal, cacheHitRate: hitRate, ttftMs: validTTFT, streamingMs: validStream, totalDurationMs: stepDur, decodeTokensPerSecond: sp.stepDecodeTPS, e2eTokensPerSecond: sp.stepE2ETPS, estimatedTokensPerSecond: sp.stepE2ETPS, estimatedSpeedExclusionReason: sp.estSpeedExclusion, speedExclusionReason: sp.speedExclusion, speedMeasurementKind: sp.speedMeasurementKind, costBreakdown: cb, source: turn.source, responseID: turn.responseID, clientSurface: turn.clientSurface, effortTier: res.effortTier)

        let tsRef: Double, dSlot: Int32, hSlot: Int32, wdMon0: UInt8, locHr: UInt8, epHour: Int64
        if let ts = turn.timestamp {
            tsRef = ts.timeIntervalSinceReferenceDate; let tb = dayKeyCache.slots(for: ts, tsRef: tsRef, dayTable: &slotBuilder.dayTable, hourTable: &slotBuilder.hourTable)
            dSlot = tb.daySlot; hSlot = tb.hourSlot; wdMon0 = tb.weekdayMon0; locHr = tb.localHour; epHour = tb.hourEpochIndex
        } else { tsRef = 0.0; dSlot = -1; hSlot = -1; wdMon0 = 255; locHr = 255; epHour = 0 }

        let convSlots = slotBuilder.resolveConversation(for: turn, resolver: conversationResolver)
        let mSlot, reqDispSlot, resDispSlot, resProvSlot: Int32
        if !res.hasSchedules {
            let ms = slotBuilder.resolveConstantModelSlots(res: res, dispName: dispName, resolvedDisplay: resolvedDisplay, matchedProviderID: matchedProvider)
            mSlot = ms.modelSlot; reqDispSlot = ms.reqDispSlot; resDispSlot = ms.resDispSlot; resProvSlot = ms.resProvSlot
        } else {
            mSlot = slotBuilder.internModel(familyID: familyID, defaultDisplayName: res.defaultDisplayName, defaultProviderID: res.defaultProviderID, supportsCaching: res.supportsCaching)
            reqDispSlot = slotBuilder.internDisplayName(dispName); resDispSlot = resolvedDisplay != nil ? slotBuilder.internDisplayName(resolvedDisplay!) : -1; resProvSlot = matchedProvider != nil ? slotBuilder.internProviderID(matchedProvider!) : -1
        }
        let isPriced = cb.totalUSD != nil; let tierBit: UInt8
        if isPriced { switch cb.provenance.sourceTier { case .modelsDev: tierBit = 1; case .liteLLM: tierBit = 2; case .bundled: tierBit = 4; case .rateSchedule: tierBit = 8; case nil: tierBit = 0 } } else { tierBit = 0 }
        let sCode: UInt8; switch turn.clientSurface ?? .unknown { case .unknown: sCode = 0; case .antigravity: sCode = 1; case .antigravityCLI: sCode = 2; case .antigravityIDE: sCode = 3; case .antigravityACP: sCode = 4 }
        var flags: UInt8 = 0
        if turn.hasExplicitCacheFields { flags |= PreparedTurnRow.flagHasExplicitCacheFields }; if hitRate != nil { flags |= PreparedTurnRow.flagHasCacheHitRate }
        if isPriced { flags |= PreparedTurnRow.flagIsPriced }; if cb.usedAboveThresholdRates { flags |= PreparedTurnRow.flagUsedAboveThreshold }
        if isPriced && !cc.hasFastPico { flags |= PreparedTurnRow.flagHasRareDecimalFallback }; if turn.timestamp != nil { flags |= PreparedTurnRow.flagHasTimestamp }; if turn.thinkingTokens != nil { flags |= PreparedTurnRow.flagHasThinkingTokens }

        let row = PreparedTurnRow(
            modelSlot: mSlot, daySlot: dSlot, hourSlot: hSlot, sessionSlot: convSlots.sessionSlot, subagentSlot: convSlots.subagentSlot,
            requestDisplaySlot: reqDispSlot, resolvedDisplaySlot: resDispSlot, resolvedProviderSlot: resProvSlot,
            flags: flags, pricingTierBit: tierBit, surfaceCode: sCode, effortSlot: res.effortTier.slotIndex, surfaceSlot: convSlots.surfaceSlot,
            localWeekdayMon0: wdMon0, localHour: locHr, hourEpochIndex: epHour,
            inputTokens: input, outputTokens: output, thinkingTokens: thinkingClamped ?? 0, cacheReadTokens: cacheRead, cacheWrite5mTokens: cacheWrite5m, cacheWrite1hTokens: cacheWrite1h,
            totalPromptTokens: turnPrompt, totalTokens: turnTotal, ttftMs: validTTFT ?? -1, qualifiedStreamingMs: sp.qualifiedStreamingMs ?? -1, qualifiedE2EDurationMs: sp.qualifiedE2EDurationMs ?? -1,
            timestampRef: tsRef, totalCostPico: cc.totalCostPico, inputCostPico: cc.inputCostPico, outputCostPico: cc.outputCostPico,
            cacheReadCostPico: cc.cacheReadCostPico, cacheWriteCostPico: cc.cacheWriteCostPico, cacheNetSavingsPico: cc.cacheNetSavingsPico, longContextSurchargePico: cc.longContextSurchargePico
        )
        return PreparedRecordPair(record: record, row: row, rareDecimals: isPriced ? cc.rareDecimals : nil, sourceTurn: keepSourceTurn ? turn : nil)
    }

    internal struct PreparedTurnRow: Sendable {
        static let flagHasExplicitCacheFields: UInt8 = 1 << 0, flagHasCacheHitRate: UInt8 = 1 << 1, flagIsPriced: UInt8 = 1 << 2
        static let flagUsedAboveThreshold: UInt8 = 1 << 3, flagHasRareDecimalFallback: UInt8 = 1 << 4, flagHasTimestamp: UInt8 = 1 << 5, flagHasThinkingTokens: UInt8 = 1 << 6

        let modelSlot, daySlot, hourSlot: Int32; var sessionSlot, subagentSlot: Int32
        let requestDisplaySlot, resolvedDisplaySlot, resolvedProviderSlot: Int32
        let flags, pricingTierBit, surfaceCode, effortSlot: UInt8; var surfaceSlot: UInt8
        let localWeekdayMon0, localHour: UInt8; let hourEpochIndex: Int64
        let inputTokens, outputTokens, thinkingTokens, cacheReadTokens, cacheWrite5mTokens, cacheWrite1hTokens, totalPromptTokens, totalTokens, ttftMs: Int64
        var qualifiedStreamingMs, qualifiedE2EDurationMs: Int64; let timestampRef: Double
        let totalCostPico, inputCostPico, outputCostPico, cacheReadCostPico, cacheWriteCostPico, cacheNetSavingsPico, longContextSurchargePico: Int64

        @inline(__always) var hasExplicitCacheFields: Bool { (flags & Self.flagHasExplicitCacheFields) != 0 }
        @inline(__always) var hasCacheHitRate: Bool { (flags & Self.flagHasCacheHitRate) != 0 }
        @inline(__always) var isPriced: Bool { (flags & Self.flagIsPriced) != 0 }
        @inline(__always) var usedAboveThreshold: Bool { (flags & Self.flagUsedAboveThreshold) != 0 }
        @inline(__always) var hasRareDecimalFallback: Bool { (flags & Self.flagHasRareDecimalFallback) != 0 }
        @inline(__always) var hasTimestamp: Bool { (flags & Self.flagHasTimestamp) != 0 }
        @inline(__always) var hasThinkingTokens: Bool { (flags & Self.flagHasThinkingTokens) != 0 }
    }

    /// Exact `Int64` picodollar accumulator with lossless `Decimal` overflow fallback and zero C calls on hot paths.
    internal struct FastDecimalSum: Sendable {
        var pico: Int64 = 0
        var overflow: Decimal = 0
        var hasOverflow: Bool = false

        @inline(__always) var isZero: Bool { pico == 0 && !hasOverflow }

        @inline(__always)
        mutating func addPico(_ p: Int64) {
            if p == 0 { return }
            let (sum, didOverflow) = pico.addingReportingOverflow(p)
            if !didOverflow {
                pico = sum
                return
            }
            overflow += UsageAggregator.decimalFromPico(p)
            hasOverflow = true
        }

        @inline(__always)
        mutating func addExact(_ exact: Decimal) {
            guard !exact.isZero else { return }
            overflow += exact
            hasOverflow = true
        }

        @inline(__always)
        mutating func add(pico turnPico: Int64?, exact: Decimal) {
            if let p = turnPico { addPico(p) } else { addExact(exact) }
        }

        @inline(__always)
        mutating func add(_ other: FastDecimalSum) {
            if other.pico != 0 { addPico(other.pico) }
            if other.hasOverflow {
                overflow += other.overflow
                hasOverflow = true
            }
        }

        @inline(__always)
        func toDecimal() -> Decimal {
            let base = UsageAggregator.decimalFromPico(pico)
            return hasOverflow ? (base + overflow) : base
        }

        @inline(__always)
        func toDoubleFast() -> Double {
            hasOverflow ? UsageAggregator.decimalToDouble(toDecimal()) : (Double(pico) / 1_000_000_000_000.0)
        }

        @inline(__always)
        func compareCost(to other: FastDecimalSum) -> ComparisonResult {
            if !hasOverflow && !other.hasOverflow {
                return pico == other.pico ? .orderedSame : (pico > other.pico ? .orderedDescending : .orderedAscending)
            }
            var l = toDecimal(), r = other.toDecimal()
            return NSDecimalCompare(&l, &r)
        }
    }

    private static let powersOf10UInt64: [UInt64] = [
        1,
        10,
        100,
        1_000,
        10_000,
        100_000,
        1_000_000,
        10_000_000,
        100_000_000,
        1_000_000_000,
        10_000_000_000,
        100_000_000_000,
        1_000_000_000_000,
        10_000_000_000_000,
        100_000_000_000_000,
        1_000_000_000_000_000,
        10_000_000_000_000_000,
        100_000_000_000_000_000,
        1_000_000_000_000_000_000
    ]

    /// Converts an exact `Decimal` USD amount into signed `Int64` picodollars (`1e-12` USD)
    /// iff representable with zero precision loss and safe headroom; otherwise returns `nil`.
    @inline(__always)
    internal static func exactPicodollars(from value: Decimal) -> Int64? {
        if value.isNaN { return nil }
        if value.isZero { return 0 }
        let length = Int(value._length)
        if length == 0 { return 0 }
        guard length <= 4 else { return nil }
        let shift = Int(value._exponent) + 12
        guard shift >= 0, shift < powersOf10UInt64.count else { return nil }

        let m = value._mantissa
        var mantissa: UInt64 = UInt64(m.0)
        if length >= 2 { mantissa |= UInt64(m.1) << 16 }
        if length >= 3 { mantissa |= UInt64(m.2) << 32 }
        if length >= 4 { mantissa |= UInt64(m.3) << 48 }

        let (scaled, overflow) = mantissa.multipliedReportingOverflow(by: powersOf10UInt64[shift])
        // Cap per-turn value to <= 1e15 picodollars ($1,000) so sums stay comfortably inside Int64.
        guard !overflow, scaled <= 1_000_000_000_000_000 else { return nil }
        let signed = Int64(scaled)
        return value._isNegative != 0 ? -signed : signed
    }

    private static func sortSlot(for sortKey: UsageRequestSortKey) -> Int? {
        switch sortKey {
        case .timeDescending: nil; case .costDescending: 0; case .tokensDescending: 1; case .ttftAscending: 2
        case .decodeSpeedDescending: 3; case .estimatedSpeedDescending: 4; case .durationDescending: 5; case .cacheHitRateDescending: 6
        }
    }

    internal struct IndexedSlotBucket: Sendable { let slot: UInt8; var acc: EffortAccumulator }

    internal struct ScalarBlockSum: Sendable {
        var totalRequests = 0, pricedRequests = 0, unpricedRequests = 0, thinkingReportedRequestCount = 0, longContextRequestCount = 0, timestampedTurnCount = 0
        var totalInputTokens: Int64 = 0, totalOutputTokens: Int64 = 0, totalThinkingTokens: Int64 = 0, totalCacheReadTokens: Int64 = 0, totalCacheWrite5mTokens: Int64 = 0, totalCacheWrite1hTokens: Int64 = 0
        var pricedInputTokens: Int64 = 0, pricedOutputTokens: Int64 = 0, pricedThinkingTokens: Int64 = 0, pricedCacheReadTokens: Int64 = 0, pricedCacheWrite5mTokens: Int64 = 0, pricedCacheWrite1hTokens: Int64 = 0
        var overallDecodeOutputSum: Int64 = 0, overallDecodeStreamingMsSum: Int64 = 0, overallE2EOutputSum: Int64 = 0, overallE2ETotalMsSum: Int64 = 0
        var freshInputPico: Int64 = 0, outputPico: Int64 = 0, cacheReadPico: Int64 = 0, cacheWritePico: Int64 = 0, longContextSurchargePico: Int64 = 0

        @inline(__always) mutating func addChecked(_ r: ScalarBlockSum) -> Bool {
            var ov = false
            @inline(__always) func a(_ dst: inout Int64, _ v: Int64) { let (s, o) = dst.addingReportingOverflow(v); if o { ov = true }; dst = s }
            totalRequests += r.totalRequests; pricedRequests += r.pricedRequests; unpricedRequests += r.unpricedRequests
            thinkingReportedRequestCount += r.thinkingReportedRequestCount; longContextRequestCount += r.longContextRequestCount; timestampedTurnCount += r.timestampedTurnCount
            a(&totalInputTokens, r.totalInputTokens); a(&totalOutputTokens, r.totalOutputTokens); a(&totalThinkingTokens, r.totalThinkingTokens)
            a(&totalCacheReadTokens, r.totalCacheReadTokens); a(&totalCacheWrite5mTokens, r.totalCacheWrite5mTokens); a(&totalCacheWrite1hTokens, r.totalCacheWrite1hTokens)
            a(&pricedInputTokens, r.pricedInputTokens); a(&pricedOutputTokens, r.pricedOutputTokens); a(&pricedThinkingTokens, r.pricedThinkingTokens)
            a(&pricedCacheReadTokens, r.pricedCacheReadTokens); a(&pricedCacheWrite5mTokens, r.pricedCacheWrite5mTokens); a(&pricedCacheWrite1hTokens, r.pricedCacheWrite1hTokens)
            a(&overallDecodeOutputSum, r.overallDecodeOutputSum); a(&overallDecodeStreamingMsSum, r.overallDecodeStreamingMsSum)
            a(&overallE2EOutputSum, r.overallE2EOutputSum); a(&overallE2ETotalMsSum, r.overallE2ETotalMsSum)
            a(&freshInputPico, r.freshInputPico); a(&outputPico, r.outputPico); a(&cacheReadPico, r.cacheReadPico)
            a(&cacheWritePico, r.cacheWritePico); a(&longContextSurchargePico, r.longContextSurchargePico)
            return ov
        }

        @inline(__always) mutating func appendTurn(_ row: PreparedTurnRow, collectPicos: Bool, rare: RareTurnDecimals? = nil) {
            totalRequests += 1
            UsageAggregator.satAdd(&totalInputTokens, row.inputTokens); UsageAggregator.satAdd(&totalOutputTokens, row.outputTokens)
            UsageAggregator.satAdd(&totalThinkingTokens, row.thinkingTokens); UsageAggregator.satAdd(&totalCacheReadTokens, row.cacheReadTokens)
            UsageAggregator.satAdd(&totalCacheWrite5mTokens, row.cacheWrite5mTokens); UsageAggregator.satAdd(&totalCacheWrite1hTokens, row.cacheWrite1hTokens)
            if row.hasThinkingTokens { thinkingReportedRequestCount += 1 }
            if row.isPriced {
                pricedRequests += 1
                UsageAggregator.satAdd(&pricedInputTokens, row.inputTokens); UsageAggregator.satAdd(&pricedOutputTokens, row.outputTokens)
                UsageAggregator.satAdd(&pricedThinkingTokens, row.thinkingTokens); UsageAggregator.satAdd(&pricedCacheReadTokens, row.cacheReadTokens)
                UsageAggregator.satAdd(&pricedCacheWrite5mTokens, row.cacheWrite5mTokens); UsageAggregator.satAdd(&pricedCacheWrite1hTokens, row.cacheWrite1hTokens)
                if row.usedAboveThreshold { longContextRequestCount += 1 }
                if collectPicos && rare == nil {
                    freshInputPico &+= row.inputCostPico; outputPico &+= row.outputCostPico
                    cacheReadPico &+= row.cacheReadCostPico; cacheWritePico &+= row.cacheWriteCostPico
                    if row.usedAboveThreshold { longContextSurchargePico &+= row.longContextSurchargePico }
                }
            } else { unpricedRequests += 1 }
            if row.qualifiedStreamingMs >= 0 {
                UsageAggregator.satAdd(&overallDecodeOutputSum, max(0, row.outputTokens - 1)); UsageAggregator.satAdd(&overallDecodeStreamingMsSum, row.qualifiedStreamingMs)
            }
            if row.qualifiedE2EDurationMs > 0 {
                UsageAggregator.satAdd(&overallE2EOutputSum, row.outputTokens); UsageAggregator.satAdd(&overallE2ETotalMsSum, row.qualifiedE2EDurationMs)
            }
            if row.hasTimestamp && row.localWeekdayMon0 < 7 && row.localHour < 24 { timestampedTurnCount += 1 }
        }

        @inline(__always) mutating func addSaturating(_ r: ScalarBlockSum) {
            totalRequests += r.totalRequests; pricedRequests += r.pricedRequests; unpricedRequests += r.unpricedRequests
            thinkingReportedRequestCount += r.thinkingReportedRequestCount; longContextRequestCount += r.longContextRequestCount; timestampedTurnCount += r.timestampedTurnCount
            UsageAggregator.satAdd(&totalInputTokens, r.totalInputTokens); UsageAggregator.satAdd(&totalOutputTokens, r.totalOutputTokens)
            UsageAggregator.satAdd(&totalThinkingTokens, r.totalThinkingTokens); UsageAggregator.satAdd(&totalCacheReadTokens, r.totalCacheReadTokens)
            UsageAggregator.satAdd(&totalCacheWrite5mTokens, r.totalCacheWrite5mTokens); UsageAggregator.satAdd(&totalCacheWrite1hTokens, r.totalCacheWrite1hTokens)
            UsageAggregator.satAdd(&pricedInputTokens, r.pricedInputTokens); UsageAggregator.satAdd(&pricedOutputTokens, r.pricedOutputTokens)
            UsageAggregator.satAdd(&pricedThinkingTokens, r.pricedThinkingTokens); UsageAggregator.satAdd(&pricedCacheReadTokens, r.pricedCacheReadTokens)
            UsageAggregator.satAdd(&pricedCacheWrite5mTokens, r.pricedCacheWrite5mTokens); UsageAggregator.satAdd(&pricedCacheWrite1hTokens, r.pricedCacheWrite1hTokens)
            UsageAggregator.satAdd(&overallDecodeOutputSum, r.overallDecodeOutputSum); UsageAggregator.satAdd(&overallDecodeStreamingMsSum, r.overallDecodeStreamingMsSum)
            UsageAggregator.satAdd(&overallE2EOutputSum, r.overallE2EOutputSum); UsageAggregator.satAdd(&overallE2ETotalMsSum, r.overallE2ETotalMsSum)
        }

        @inline(__always) func subtracting(_ b: ScalarBlockSum) -> ScalarBlockSum {
            ScalarBlockSum(totalRequests: totalRequests - b.totalRequests, pricedRequests: pricedRequests - b.pricedRequests, unpricedRequests: unpricedRequests - b.unpricedRequests, thinkingReportedRequestCount: thinkingReportedRequestCount - b.thinkingReportedRequestCount, longContextRequestCount: longContextRequestCount - b.longContextRequestCount, timestampedTurnCount: timestampedTurnCount - b.timestampedTurnCount, totalInputTokens: totalInputTokens - b.totalInputTokens, totalOutputTokens: totalOutputTokens - b.totalOutputTokens, totalThinkingTokens: totalThinkingTokens - b.totalThinkingTokens, totalCacheReadTokens: totalCacheReadTokens - b.totalCacheReadTokens, totalCacheWrite5mTokens: totalCacheWrite5mTokens - b.totalCacheWrite5mTokens, totalCacheWrite1hTokens: totalCacheWrite1hTokens - b.totalCacheWrite1hTokens, pricedInputTokens: pricedInputTokens - b.pricedInputTokens, pricedOutputTokens: pricedOutputTokens - b.pricedOutputTokens, pricedThinkingTokens: pricedThinkingTokens - b.pricedThinkingTokens, pricedCacheReadTokens: pricedCacheReadTokens - b.pricedCacheReadTokens, pricedCacheWrite5mTokens: pricedCacheWrite5mTokens - b.pricedCacheWrite5mTokens, pricedCacheWrite1hTokens: pricedCacheWrite1hTokens - b.pricedCacheWrite1hTokens, overallDecodeOutputSum: overallDecodeOutputSum - b.overallDecodeOutputSum, overallDecodeStreamingMsSum: overallDecodeStreamingMsSum - b.overallDecodeStreamingMsSum, overallE2EOutputSum: overallE2EOutputSum - b.overallE2EOutputSum, overallE2ETotalMsSum: overallE2ETotalMsSum - b.overallE2ETotalMsSum, freshInputPico: freshInputPico - b.freshInputPico, outputPico: outputPico - b.outputPico, cacheReadPico: cacheReadPico - b.cacheReadPico, cacheWritePico: cacheWritePico - b.cacheWritePico, longContextSurchargePico: longContextSurchargePico - b.longContextSurchargePico)
        }

        @inline(__always) mutating func applySpeedPatch(_ p: UsageAggregator.SpeedBlockPatch) -> Bool {
            let dOut = overallDecodeOutputSum &+ p.decodeOutputDelta, dMs = overallDecodeStreamingMsSum &+ p.decodeMsDelta
            let eOut = overallE2EOutputSum &+ p.e2eOutputDelta, eMs = overallE2ETotalMsSum &+ p.e2eMsDelta
            if overallDecodeOutputSum >= (1 << 60) || overallDecodeStreamingMsSum >= (1 << 60) || overallE2EOutputSum >= (1 << 60) || overallE2ETotalMsSum >= (1 << 60) || dOut < 0 || dMs < 0 || eOut < 0 || eMs < 0 { return false }
            overallDecodeOutputSum = dOut; overallDecodeStreamingMsSum = dMs; overallE2EOutputSum = eOut; overallE2ETotalMsSum = eMs; return true
        }
    }

    internal struct MatrixCellBucket: Sendable { let cellIdx: UInt8; var acc: MatrixCellAccumulator }

    internal struct TimeBlock: Sendable {
        var startRow, endRow: Int32; let ttftCount: Int32; var scalar: ScalarBlockSum
        let days, hours: [TimeBucketAccumulator]; let matrixCells: [MatrixCellBucket]; let effortBuckets, surfaceBuckets: [IndexedSlotBucket]
        var models: [ModelAccumulator]; let sessions: [SessionTreeAccumulator]; let sessionSurfaceMasks: [UInt8]; let subagents: [SubagentAccumulator]; let subagentSurfaceMasks: [UInt8]
    }

    internal final class QueryAccelerator: Sendable {
        static let flagLongContext: UInt8 = 1 << 0, flagLowCache: UInt8 = 1 << 1, flagHighThinking: UInt8 = 1 << 2
        static let flagPriced: UInt8 = 1 << 3, flagTimedPrimary: UInt8 = 1 << 4, flagTimestamp: UInt8 = 1 << 5

        struct LazySearchColumns: Sendable {
            let daySlot, turnConvVocabSlot, turnModelSearchSlot: [Int32]
            let localWeekdayMon0, localHour, effortSlot, rawSurfaceSlot, flags: [UInt8]
            let convStrings, modelStrings: [[String]]; let daySlotByKey, modelSlotByFamilyID: [String: Int32]; let hasAnyResponseID: Bool
        }
        private struct LazyCache: Sendable {
            var searchColumns: LazySearchColumns? = nil; var sortedOrders: [[Int32]?] = Array(repeating: nil, count: 7)
            var stepPoints: [UsageSessionStepPoint]? = nil; var stepNeedsSort: [UInt8] = []; var allTimeSnapshot: UsageAggregateSnapshot? = nil
            var burnCacheHour: Int64 = Int64.min; var burnCache: (state: UsageBurnRateState, detail: UsageBurnRateDetail)? = nil
        }

        let blocks: [TimeBlock]; let prefixSums: [ScalarBlockSum]; let prefixHasOverflow: Bool
        let rareRecordIndices, sessionStepOffsets, sessionStepIndices, modelSlot: [Int32]; let ttftMs: [Int64]
        private let cacheLock = OSAllocatedUnfairLock(initialState: LazyCache())

        init(blocks: [TimeBlock], prefixSums: [ScalarBlockSum], prefixHasOverflow: Bool, rareRecordIndices: [Int32], sessionStepOffsets: [Int32], sessionStepIndices: [Int32], modelSlot: [Int32], ttftMs: [Int64]) {
            self.blocks = blocks; self.prefixSums = prefixSums; self.prefixHasOverflow = prefixHasOverflow
            self.rareRecordIndices = rareRecordIndices; self.sessionStepOffsets = sessionStepOffsets; self.sessionStepIndices = sessionStepIndices
            self.modelSlot = modelSlot; self.ttftMs = ttftMs
        }

        func rolling5hBurnRate(now: Date, epochHours: [EpochHourRecord]) -> (state: UsageBurnRateState, detail: UsageBurnRateDetail) {
            let h = UsageAggregator.epochHourIndex(for: now)
            if let hit = cacheLock.withLock({ $0.burnCacheHour == h ? $0.burnCache : nil }) { return hit }
            let res = UsageAggregator.computeRolling5hBurnRateWithDetail(now: now, epochHours: epochHours)
            cacheLock.withLock { $0.burnCacheHour = h; $0.burnCache = res }; return res
        }

        func cachedStepPointsIfReady() -> ([UsageSessionStepPoint], [UInt8])? {
            cacheLock.withLock { guard let sp = $0.stepPoints else { return nil }; return (sp, $0.stepNeedsSort) }
        }

        func cachedAllTimeSnapshot(now: Date, catalogs: SlotCatalogs) -> UsageAggregateSnapshot? {
            guard let base = cacheLock.withLock({ $0.allTimeSnapshot }) else { return nil }
            if base.generatedAt == now { return base }
            let sameHour = UsageAggregator.epochHourIndex(for: now) == UsageAggregator.epochHourIndex(for: base.generatedAt)
            let (_, todayID) = UsageAggregator.todayCivilComponents(for: now, calendar: catalogs.calendar)
            let sameDay = (todayID == base.calendarHeatmap.referenceDayID)
            let burn = sameHour ? (state: base.rolling5hBurnRate, detail: base.rolling5hBurnRateDetail) : UsageAggregator.computeRolling5hBurnRateWithDetail(now: now, epochHours: catalogs.epochHours)
            let rhythm = sameDay ? base.historicalRhythm : UsageAggregator.resliceHistoricalRhythm(reusing: base.historicalRhythm, catalogs: catalogs, cutoffDate: nil, now: now)
            let calHeatmap = sameDay ? base.calendarHeatmap : UsageAggregator.buildCalendarHeatmap(fromHistory: catalogs.allHistoryDays, cutoffDate: nil, referenceNow: now, calendar: catalogs.calendar, previousHeatmap: base.calendarHeatmap)
            let updated = UsageAggregateSnapshot(
                timeRange: base.timeRange, generatedAt: now, totalRequests: base.totalRequests, pricedRequests: base.pricedRequests, unpricedRequests: base.unpricedRequests,
                totalInputTokens: base.totalInputTokens, totalOutputTokens: base.totalOutputTokens, totalThinkingTokens: base.totalThinkingTokens,
                totalCacheReadTokens: base.totalCacheReadTokens, totalCacheWrite5mTokens: base.totalCacheWrite5mTokens, totalCacheWrite1hTokens: base.totalCacheWrite1hTokens,
                overallCacheHitRate: base.overallCacheHitRate, weightedDecodeTokensPerSecond: base.weightedDecodeTokensPerSecond,
                weightedE2ETokensPerSecond: base.weightedE2ETokensPerSecond, weightedEstimatedTokensPerSecond: base.weightedEstimatedTokensPerSecond,
                medianTTFTMs: base.medianTTFTMs, totalCostUSD: base.totalCostUSD, models: base.models, dailyBuckets: base.dailyBuckets, hourlyBuckets: base.hourlyBuckets,
                requests: base.requests, finOps: base.finOps, costAnatomy: base.costAnatomy, sessionTrees: base.sessionTrees, workspaces: base.workspaces,
                sessionScatterPoints: base.sessionScatterPoints, effortTiers: base.effortTiers, clientSurfaces: base.clientSurfaces,
                activityMatrix: base.activityMatrix, calendarHeatmap: calHeatmap, historicalRhythm: rhythm,
                rolling5hBurnRate: burn.state, rolling5hBurnRateDetail: burn.detail, metadataAvailability: base.metadataAvailability
            )
            cacheLock.withLock { $0.allTimeSnapshot = updated }; return updated
        }

        func storeAllTimeSnapshot(_ snap: UsageAggregateSnapshot) { cacheLock.withLock { if $0.allTimeSnapshot == nil { $0.allTimeSnapshot = snap } } }

        func stepPointsAndFlags(records: [UsageRequestRecord], rows: [PreparedTurnRow], catalogs: SlotCatalogs) -> (points: [UsageSessionStepPoint], needsSort: [UInt8]) {
            if let cached: ([UsageSessionStepPoint], [UInt8]) = cacheLock.withLock({ guard let sp = $0.stepPoints else { return nil }; return (sp, $0.stepNeedsSort) }) { return cached }
            let n = rows.count, ph = UsageSessionStepPoint(conversationID: "", stepIndex: 0, timestamp: nil, totalPromptTokens: 0, outputTokens: 0, costUSD: .zero, cacheHitRate: nil, usedAboveThreshold: false, modelDisplayName: "", isSubagent: false, agentName: nil)
            var out = [UsageSessionStepPoint](repeating: ph, count: n), writePos = sessionStepOffsets, needsSort = [UInt8](repeating: 0, count: catalogs.sessions.count), i = n - 1
            while i >= 0 {
                let r = records[i], row = rows[i], s = Int(row.sessionSlot), wp = Int(writePos[s]), sLo = Int(sessionStepOffsets[s]), subIdx = Int(row.subagentSlot), isSub = subIdx >= 0
                let pt = UsageSessionStepPoint(conversationID: r.turnKey.conversationID, stepIndex: r.turnKey.stepIndex, timestamp: r.timestamp, totalPromptTokens: r.totalPromptTokens, outputTokens: r.outputTokens, costUSD: r.costBreakdown.totalUSD ?? .zero, cacheHitRate: r.cacheHitRate, usedAboveThreshold: r.costBreakdown.usedAboveThresholdRates, modelDisplayName: r.displayName, isSubagent: isSub, agentName: isSub ? catalogs.subagents[subIdx].agentName : nil)
                if wp > sLo, UsageAggregator.isStepChronologicallyBefore(pt, out[wp - 1]) { needsSort[s] = 1 }
                out[wp] = pt; writePos[s] = Int32(wp + 1); i -= 1
            }
            let finalOut = out, finalNeedsSort = needsSort
            return cacheLock.withLock { if let ex = $0.stepPoints { return (ex, $0.stepNeedsSort) }; $0.stepPoints = finalOut; $0.stepNeedsSort = finalNeedsSort; return (finalOut, finalNeedsSort) }
        }

        private func getSearchColumns(records: [UsageRequestRecord], rows: [PreparedTurnRow], catalogs: SlotCatalogs, conversationMetadata: [String: UsageConversationMetadata]) -> LazySearchColumns {
            if let ex = cacheLock.withLock({ $0.searchColumns }) { return ex }
            let n = rows.count
            var dSlotCol = [Int32](repeating: -1, count: n), wdCol = [UInt8](repeating: 255, count: n), hrCol = [UInt8](repeating: 255, count: n)
            var effCol = [UInt8](repeating: 0, count: n), rawSurfCol = [UInt8](repeating: 0, count: n), flagsCol = [UInt8](repeating: 0, count: n)
            var convVocabCol = [Int32](repeating: 0, count: n), modelVocabCol = [Int32](repeating: 0, count: n), hasAnyResp = false
            var convStrings: [[String]] = [], convVocabByID: [String: Int32] = [:]; convVocabByID.reserveCapacity(min(conversationMetadata.count + 32, max(16, n / 8)))
            var modelStrings: [[String]] = [], modelVocabMap: [ModelSearchTuple: Int32] = [:]; modelVocabMap.reserveCapacity(max(8, catalogs.models.count * 2))
            for i in 0..<n {
                let row = rows[i], rec = records[i]; dSlotCol[i] = row.daySlot; wdCol[i] = row.localWeekdayMon0; hrCol[i] = row.localHour; effCol[i] = row.effortSlot
                if !hasAnyResp && rec.responseID != nil { hasAnyResp = true }
                let convID = rec.turnKey.conversationID
                rawSurfCol[i] = UsageAggregator.surfaceSlotIndex(for: (rec.clientSurface != nil && rec.clientSurface != .unknown) ? rec.clientSurface! : (conversationMetadata[convID]?.clientSurface ?? .unknown))
                var qf: UInt8 = 0
                if row.usedAboveThreshold || UsageDiagnosticThresholds.isLongContext(totalPromptTokens: row.totalPromptTokens) { qf |= Self.flagLongContext }
                if UsageDiagnosticThresholds.isLowCache(cacheHitRate: rec.cacheHitRate) { qf |= Self.flagLowCache }
                if UsageDiagnosticThresholds.isHighThinking(thinkingTokens: row.thinkingTokens, outputTokens: row.outputTokens) { qf |= Self.flagHighThinking }
                if row.isPriced { qf |= Self.flagPriced }; if rec.primaryTokensPerSecond != nil { qf |= Self.flagTimedPrimary }; if row.hasTimestamp { qf |= Self.flagTimestamp }
                flagsCol[i] = qf
                if let cv = convVocabByID[convID] { convVocabCol[i] = cv } else {
                    let cv = Int32(convStrings.count); convVocabByID[convID] = cv; var fields: [String] = []
                    @inline(__always) func addConv(_ id: String, _ m: UsageConversationMetadata?) { fields.append(id); if let t = m?.title, !t.isEmpty { fields.append(t) }; if let w = m?.workspaceURI, !w.isEmpty { fields.append(w) } }
                    let meta = conversationMetadata[convID]; addConv(convID, meta)
                    if var pid = meta?.parentConversationID {
                        var vis: Set<String> = [convID], d = 0
                        while d < UsageAggregator.maxParentTraversalDepth, vis.insert(pid).inserted { let pm = conversationMetadata[pid]; addConv(pid, pm); guard let np = pm?.parentConversationID else { break }; pid = np; d += 1 }
                    }
                    convStrings.append(fields); convVocabCol[i] = cv
                }
                let mTuple = ModelSearchTuple(fam: rec.canonicalFamilyID, raw: rec.rawModelID, dispOpt: rec.displayModelID, name: rec.displayName)
                if let mv = modelVocabMap[mTuple] { modelVocabCol[i] = mv } else {
                    let mv = Int32(modelStrings.count); modelVocabMap[mTuple] = mv
                    var f = [rec.displayName, rec.rawModelID, rec.canonicalFamilyID]; if let dm = rec.displayModelID, !dm.isEmpty, dm != rec.rawModelID { f.append(dm) }
                    modelStrings.append(f); modelVocabCol[i] = mv
                }
            }
            var daySlotByKey: [String: Int32] = [:]; daySlotByKey.reserveCapacity(catalogs.days.count); for (idx, d) in catalogs.days.enumerated() { daySlotByKey[d.dayKey] = Int32(idx) }
            var modelSlotByFamilyID: [String: Int32] = [:]; modelSlotByFamilyID.reserveCapacity(catalogs.models.count); for (idx, m) in catalogs.models.enumerated() { modelSlotByFamilyID[m.canonicalFamilyID] = Int32(idx) }
            let cols = LazySearchColumns(daySlot: dSlotCol, turnConvVocabSlot: convVocabCol, turnModelSearchSlot: modelVocabCol, localWeekdayMon0: wdCol, localHour: hrCol, effortSlot: effCol, rawSurfaceSlot: rawSurfCol, flags: flagsCol, convStrings: convStrings, modelStrings: modelStrings, daySlotByKey: daySlotByKey, modelSlotByFamilyID: modelSlotByFamilyID, hasAnyResponseID: hasAnyResp)
            return cacheLock.withLock { if let ex = $0.searchColumns { return ex }; $0.searchColumns = cols; return cols }
        }

        private func buildAndCacheSortedOrder(slot: Int, records: [UsageRequestRecord], rows: [PreparedTurnRow]) -> [Int32] {
            if let ex = cacheLock.withLock({ $0.sortedOrders[slot] }) { return ex }
            let order = sortSubset(indices: (0..<rows.count).map(Int32.init), slot: slot, records: records, rows: rows)
            return cacheLock.withLock { if let ex = $0.sortedOrders[slot] { return ex }; $0.sortedOrders[slot] = order; return order }
        }

        private func sortSubset(indices: [Int32], slot: Int, records: [UsageRequestRecord], rows: [PreparedTurnRow]) -> [Int32] {
            guard indices.count > 1 else { return indices }
            switch slot {
            case 0:
                var hasRareCost = false; for idx in indices where rows[Int(idx)].hasRareDecimalFallback { hasRareCost = true; break }
                if !hasRareCost {
                    return indices.sorted { a, b in
                        let ia = Int(a), ib = Int(b), ra = rows[ia], rb = rows[ib], pa = ra.isPriced, pb = rb.isPriced
                        if pa != pb { return pa }; if pa && ra.totalCostPico != rb.totalCostPico { return ra.totalCostPico > rb.totalCostPico }
                        return ra.totalTokens != rb.totalTokens ? (ra.totalTokens > rb.totalTokens) : (a < b)
                    }
                }
                return indices.sorted { a, b in
                    let ia = Int(a), ib = Int(b), ca = records[ia].totalCostUSD, cb = records[ib].totalCostUSD
                    if (ca != nil) != (cb != nil) { return ca != nil }
                    if let ca, let cb {
                        if !rows[ia].hasRareDecimalFallback && !rows[ib].hasRareDecimalFallback { let pa = rows[ia].totalCostPico, pb = rows[ib].totalCostPico; if pa != pb { return pa > pb } }
                        else { var la = ca, rbDec = cb; let cmp = NSDecimalCompare(&la, &rbDec); if cmp != .orderedSame { return cmp == .orderedDescending } }
                    }
                    return rows[ia].totalTokens != rows[ib].totalTokens ? (rows[ia].totalTokens > rows[ib].totalTokens) : (a < b)
                }
            case 1: return indices.sorted { let va = rows[Int($0)].totalTokens, vb = rows[Int($1)].totalTokens; return va != vb ? (va > vb) : ($0 < $1) }
            case 2: return indices.sorted { let va = ttftMs[Int($0)], vb = ttftMs[Int($1)], ha = va >= 0, hb = vb >= 0; return ha != hb ? ha : (ha && va != vb ? (va < vb) : ($0 < $1)) }
            case 3: return indices.sorted { let da = records[Int($0)].decodeTokensPerSecond, db = records[Int($1)].decodeTokensPerSecond; return (da != nil) != (db != nil) ? da != nil : ((da != nil && da! != db!) ? (da! > db!) : ($0 < $1)) }
            case 4:
                return indices.sorted { a, b in
                    let ra = records[Int(a)], rb = records[Int(b)]
                    let ta: UInt8 = switch ra.speedMeasurementKind { case .exactDecode: 2; case .bufferedE2E: 1; case .unmeasured: 0 }
                    let tb: UInt8 = switch rb.speedMeasurementKind { case .exactDecode: 2; case .bufferedE2E: 1; case .unmeasured: 0 }
                    if ta != tb { return ta > tb }; if ta != 0, let pa = ra.primaryTokensPerSecond, let pb = rb.primaryTokensPerSecond, pa != pb { return pa > pb }; return a < b
                }
            case 5: return indices.sorted { let da = records[Int($0)].totalDurationMs, db = records[Int($1)].totalDurationMs; return (da != nil) != (db != nil) ? da != nil : ((da != nil && da! != db!) ? (da! > db!) : ($0 < $1)) }
            default: return indices.sorted { let ca = records[Int($0)].cacheHitRate, cb = records[Int($1)].cacheHitRate; return (ca != nil) != (cb != nil) ? ca != nil : ((ca != nil && ca! != cb!) ? (ca! > cb!) : ($0 < $1)) }
            }
        }

        private func collectBitsetMatches(fullOrder: [Int32], bitset: [UInt64], effLo: Int, effHi: Int, matchCount: Int) -> [Int32] {
            var out: [Int32] = []; out.reserveCapacity(matchCount)
            for idx in fullOrder { let raw = Int(idx); if raw >= effLo && raw < effHi { let rel = raw - effLo; if ((bitset[rel >> 6] >> (rel & 63)) & 1) != 0 { out.append(idx) } } }
            return out
        }

        func filterAndSortIndices(
            in effRange: Range<Int>, records: [UsageRequestRecord], rows: [PreparedTurnRow], catalogs: SlotCatalogs,
            conversationMetadata: [String: UsageConversationMetadata], calendar: Calendar,
            modelFamilyID: String?, timingFilter: UsageRequestTimingFilter, sortKey: UsageRequestSortKey,
            heatmapDrillFilter: UsageHeatmapDrillFilter?, diagnosticFilter: UsageRequestDiagnosticFilter,
            requestAttributionFilter: UsageRequestAttributionFilter?, searchQuery: String?
        ) -> [Int32] {
            let effLo = effRange.lowerBound, effHi = effRange.upperBound; guard effLo < effHi else { return [] }
            let attrFamilyID: String?; var reqEffort: UInt8 = 255, reqRawSurface: UInt8 = 255
            switch requestAttributionFilter {
            case .modelFamily(let fid): attrFamilyID = fid
            case .effortTier(let t): attrFamilyID = nil; reqEffort = t.slotIndex
            case .clientSurface(let s): attrFamilyID = nil; reqRawSurface = UsageAggregator.surfaceSlotIndex(for: s)
            case .none: attrFamilyID = nil
            }
            if let a = modelFamilyID, let b = attrFamilyID, a != b { return [] }
            let trimmedQ = searchQuery?.trimmingCharacters(in: .whitespacesAndNewlines)
            let query = (trimmedQ != nil && !trimmedQ!.isEmpty) ? trimmedQ!.lowercased() : nil
            let hasFilter = modelFamilyID != nil || timingFilter != .all || heatmapDrillFilter != nil || diagnosticFilter != .all || reqEffort != 255 || reqRawSurface != 255 || attrFamilyID != nil || query != nil
            let sortSlot = UsageAggregator.sortSlot(for: sortKey)
            if !hasFilter {
                guard let sortSlot else { return (effLo..<effHi).map(Int32.init) }
                let fullOrder = buildAndCacheSortedOrder(slot: sortSlot, records: records, rows: rows)
                if effLo == 0 && effHi == records.count { return fullOrder }
                var out: [Int32] = []; out.reserveCapacity(effHi - effLo); for idx in fullOrder { let i = Int(idx); if i >= effLo && i < effHi { out.append(idx) } }; return out
            }
            let cols = getSearchColumns(records: records, rows: rows, catalogs: catalogs, conversationMetadata: conversationMetadata)
            var reqModelSlot: Int32 = -1; if let tf = modelFamilyID ?? attrFamilyID { guard let ms = cols.modelSlotByFamilyID[tf] else { return [] }; reqModelSlot = ms }
            var targetDaySlot: Int32 = -1, targetWD: UInt8 = 255, targetHourLo: UInt8 = 255, fallbackCache: DayKeyCache? = nil, slowDrill: UsageHeatmapDrillFilter? = nil
            if let heatmapDrillFilter {
                if calendar == catalogs.calendar {
                    switch heatmapDrillFilter {
                    case .calendarDay(let dk): guard let ds = cols.daySlotByKey[dk] else { return [] }; targetDaySlot = ds
                    case .weekdayHourPair(let wd, let hs): guard wd >= 0, wd < 7 else { return [] }; targetWD = UInt8(wd); targetHourLo = UInt8(max(0, min(255, hs)))
                    }
                } else { fallbackCache = DayKeyCache(calendar: calendar); slowDrill = heatmapDrillFilter }
            }
            var needleUTF8: [UInt8] = [], needleASCII = true, modelMask: [Bool] = [], convMask: [Bool] = [], needleLen = 0
            if let q = query {
                needleUTF8 = Array(q.utf8); needleLen = needleUTF8.count; needleASCII = needleUTF8.allSatisfy { $0 < 0x80 }
                modelMask = cols.modelStrings.map { $0.contains { RequestSearchMatcher.containsQueryUTF8($0, normalizedQuery: q, needleUTF8: needleUTF8, needleIsASCII: needleASCII) } }
                convMask = cols.convStrings.map { $0.contains { RequestSearchMatcher.containsQueryUTF8($0, normalizedQuery: q, needleUTF8: needleUTF8, needleIsASCII: needleASCII) } }
            }
            let diagBit: UInt8; switch diagnosticFilter { case .all, .unpriced: diagBit = 0; case .longContext: diagBit = Self.flagLongContext; case .lowCache: diagBit = Self.flagLowCache; case .highThinking: diagBit = Self.flagHighThinking }
            let wantUnpriced = (diagnosticFilter == .unpriced), reqTimed = (timingFilter == .timedOnly), preCachedOrder = sortSlot.flatMap { slot in cacheLock.withLock { $0.sortedOrders[slot] } }, useBitset = (preCachedOrder != nil)
            var matched: [Int32] = [], bitset: [UInt64] = useBitset ? [UInt64](repeating: 0, count: ((effHi - effLo) + 63) >> 6) : [], matchCount = 0
            if !useBitset { matched.reserveCapacity(min(effHi - effLo, 1_024)) }
            let mSlots = modelSlot, dSlots = cols.daySlot, fCol = cols.flags, effCol = cols.effortSlot, rawCol = cols.rawSurfaceSlot
            let wdCol = cols.localWeekdayMon0, hrCol = cols.localHour, mVocab = cols.turnModelSearchSlot, cVocab = cols.turnConvVocabSlot, checkResp = cols.hasAnyResponseID

            for i in effLo..<effHi {
                if reqModelSlot >= 0 && mSlots[i] != reqModelSlot { continue }
                let f = fCol[i]
                if (reqTimed && (f & Self.flagTimedPrimary) == 0) || (diagBit != 0 && (f & diagBit) == 0) || (wantUnpriced && (f & Self.flagPriced) != 0) { continue }
                if (reqEffort != 255 && effCol[i] != reqEffort) || (reqRawSurface != 255 && rawCol[i] != reqRawSurface) || (targetDaySlot >= 0 && dSlots[i] != targetDaySlot) { continue }
                if targetWD != 255 {
                    if (f & Self.flagTimestamp) == 0 || wdCol[i] != targetWD || hrCol[i] < targetHourLo || hrCol[i] >= targetHourLo &+ 2 { continue }
                } else if let slowDrill {
                    guard (f & Self.flagTimestamp) != 0, let ts = records[i].timestamp else { continue }; let info = fallbackCache!.dayAndHourInfo(for: ts)
                    switch slowDrill {
                    case .calendarDay(let dk): if info.dayKey != dk { continue }
                    case .weekdayHourPair(let wd, let hs): if Int(info.weekdayMon0) != wd || info.hourOfDay < hs || info.hourOfDay >= hs + 2 { continue }
                    }
                }
                if let q = query, !modelMask[Int(mVocab[i])] && !convMask[Int(cVocab[i])] {
                    guard checkResp, let resp = records[i].responseID, resp.utf8.count >= needleLen, RequestSearchMatcher.containsQueryUTF8(resp, normalizedQuery: q, needleUTF8: needleUTF8, needleIsASCII: needleASCII) else { continue }
                }
                matchCount += 1; if useBitset { let rel = i - effLo; bitset[rel >> 6] |= (UInt64(1) << (rel & 63)) } else { matched.append(Int32(i)) }
            }
            guard matchCount > 0 else { return [] }; guard let sortSlot else { return matched }
            if let fullOrder = preCachedOrder { return collectBitsetMatches(fullOrder: fullOrder, bitset: bitset, effLo: effLo, effHi: effHi, matchCount: matchCount) }
            if matched.count <= max(512, records.count >> 3) { return sortSubset(indices: matched, slot: sortSlot, records: records, rows: rows) }
            let fullOrder = buildAndCacheSortedOrder(slot: sortSlot, records: records, rows: rows)
            var bs = [UInt64](repeating: 0, count: ((effHi - effLo) + 63) >> 6); for idx in matched { let rel = Int(idx) - effLo; bs[rel >> 6] |= (UInt64(1) << (rel & 63)) }
            return collectBitsetMatches(fullOrder: fullOrder, bitset: bs, effLo: effLo, effHi: effHi, matchCount: matchCount)
        }
    }

    @inline(__always) private static func internLocal<T>(slot: Int32, map: inout [Int32], items: inout [T], make: () -> T) -> Int {
        let r = Int(slot); var l = Int(map[r]); if l < 0 { l = items.count; map[r] = Int32(l); items.append(make()) }; return l
    }
    @inline(__always) internal static func lowerBoundInt32(_ arr: [Int32], lo: Int, hi: Int, target: Int32) -> Int {
        var l = lo, r = hi; while l < r { let m = l + (r - l) / 2; if arr[m] < target { l = m + 1 } else { r = m } }; return l
    }
    @inline(__always) internal static func upperBoundInt(_ arr: [Int], target: Int) -> Int {
        var l = 0, r = arr.count; while l < r { let m = l + (r - l) / 2; if arr[m] <= target { l = m + 1 } else { r = m } }; return l
    }
    private struct ModelSearchTuple: Hashable { let fam, raw: String; let dispOpt: String?; let name: String }

    private static func buildQueryAccelerator(records _: [UsageRequestRecord], rows: [PreparedTurnRow], catalogs: SlotCatalogs, incrementalReuse: IncrementalAcceleratorReuse? = nil) -> QueryAccelerator {
        let n = rows.count
        var mSlotCol = [Int32](repeating: 0, count: n), ttftCol = [Int64](repeating: -1, count: n), rareRecordIndices: [Int32] = [], sessCounts = [Int32](repeating: 0, count: catalogs.sessions.count)
        var blocks: [TimeBlock] = []; blocks.reserveCapacity(max(1, n / 48 + 2))
        var firstReuseIdx = Int.max, rebuildEnd = n
        if let reuse = incrementalReuse, !reuse.previous.blocks.isEmpty {
            let pb = reuse.previous.blocks; var idx = 0
            while idx < pb.count && Int(pb[idx].startRow) < reuse.firstTailPrevIdx { idx += 1 }
            while idx < pb.count && (Int(pb[idx].startRow) + reuse.tailShift) < 48 { idx += 1 }
            if idx < pb.count { firstReuseIdx = idx; rebuildEnd = Int(pb[idx].startRow) + reuse.tailShift }
        }
        if rebuildEnd > 0 {
            var bDayToLocal = [Int32](repeating: -1, count: catalogs.days.count), bHourToLocal = [Int32](repeating: -1, count: catalogs.hours.count), bMatToLocal = [Int16](repeating: -1, count: 168)
            var bModelToLocal = [Int32](repeating: -1, count: catalogs.models.count), bSessToLocal = [Int32](repeating: -1, count: catalogs.sessions.count), bSubToLocal = [Int32](repeating: -1, count: catalogs.subagents.count)
            var bStart = 0, bCount = 0, bTTFTCount: Int32 = 0, bScalar = ScalarBlockSum(), bDays: [TimeBucketAccumulator] = [], bHours: [TimeBucketAccumulator] = [], bMatCells: [MatrixCellBucket] = []
            var bEfforts = [EffortAccumulator](repeating: EffortAccumulator(), count: 5), bSurfaces = [SurfaceAccumulator](repeating: SurfaceAccumulator(), count: 5)
            var bEffortMask: UInt8 = 0, bSurfaceMask: UInt8 = 0, bModels: [ModelAccumulator] = [], bSessions: [SessionTreeAccumulator] = [], bSessMasks: [UInt8] = [], bSubagents: [SubagentAccumulator] = [], bSubMasks: [UInt8] = []
            func flushBlock(endRow: Int) {
                guard bCount > 0 else { return }
                var effOut: [IndexedSlotBucket] = []; if bEffortMask != 0 { for s in 0..<5 where (bEffortMask & (UInt8(1) << s)) != 0 { effOut.append(IndexedSlotBucket(slot: UInt8(s), acc: bEfforts[s])); bEfforts[s] = EffortAccumulator() } }
                var surfOut: [IndexedSlotBucket] = []; if bSurfaceMask != 0 { for s in 0..<5 where (bSurfaceMask & (UInt8(1) << s)) != 0 { surfOut.append(IndexedSlotBucket(slot: UInt8(s), acc: bSurfaces[s])); bSurfaces[s] = SurfaceAccumulator() } }
                blocks.append(TimeBlock(startRow: Int32(bStart), endRow: Int32(endRow), ttftCount: bTTFTCount, scalar: bScalar, days: bDays, hours: bHours, matrixCells: bMatCells, effortBuckets: effOut, surfaceBuckets: surfOut, models: bModels, sessions: bSessions, sessionSurfaceMasks: bSessMasks, subagents: bSubagents, subagentSurfaceMasks: bSubMasks))
                for d in bDays { bDayToLocal[Int(d.slot)] = -1 }; for h in bHours { bHourToLocal[Int(h.slot)] = -1 }; for mc in bMatCells { bMatToLocal[Int(mc.cellIdx)] = -1 }
                for m in bModels { bModelToLocal[Int(m.modelSlot)] = -1 }; for s in bSessions { bSessToLocal[Int(s.sessionSlot)] = -1 }; for sub in bSubagents { bSubToLocal[Int(sub.subagentSlot)] = -1 }
                bDays.removeAll(keepingCapacity: true); bHours.removeAll(keepingCapacity: true); bMatCells.removeAll(keepingCapacity: true); bModels.removeAll(keepingCapacity: true); bSessions.removeAll(keepingCapacity: true); bSessMasks.removeAll(keepingCapacity: true); bSubagents.removeAll(keepingCapacity: true); bSubMasks.removeAll(keepingCapacity: true)
                bScalar = ScalarBlockSum(); bEffortMask = 0; bSurfaceMask = 0; bCount = 0; bTTFTCount = 0
            }
            for i in 0..<rebuildEnd {
                let row = rows[i]; if bCount >= 48 { flushBlock(endRow: i); bStart = i }; bCount += 1
                mSlotCol[i] = row.modelSlot; ttftCol[i] = row.ttftMs; if row.ttftMs >= 0 { bTTFTCount += 1 }; sessCounts[Int(row.sessionSlot)] += 1
                let isRare = row.hasRareDecimalFallback, rare = isRare ? catalogs.rareDecimalsByRecordIndex[i] : nil; if isRare { rareRecordIndices.append(Int32(i)) }
                let turnCW = UsageTokenLimits.saturatingAdd(row.cacheWrite5mTokens, row.cacheWrite1hTokens); bScalar.appendTurn(row, collectPicos: !isRare)
                if row.daySlot >= 0 { let dl = internLocal(slot: row.daySlot, map: &bDayToLocal, items: &bDays) { DailyAccumulator(daySlot: row.daySlot) }; bDays[dl].appendRow(row, turnCacheWrite: turnCW, rare: rare) }
                if row.hourSlot >= 0 { let hl = internLocal(slot: row.hourSlot, map: &bHourToLocal, items: &bHours) { HourlyAccumulator(hourSlot: row.hourSlot) }; bHours[hl].appendRow(row, turnCacheWrite: turnCW, rare: rare) }
                if row.hasTimestamp && row.localWeekdayMon0 < 7 && row.localHour < 24 {
                    let mci = Int(row.localWeekdayMon0) * 24 + Int(row.localHour); var ml = Int(bMatToLocal[mci])
                    if ml < 0 { ml = bMatCells.count; bMatToLocal[mci] = Int16(ml); bMatCells.append(MatrixCellBucket(cellIdx: UInt8(mci), acc: MatrixCellAccumulator())) }; bMatCells[ml].acc.appendRow(row, rare: rare)
                }
                bEffortMask |= (UInt8(1) << row.effortSlot); bEfforts[Int(row.effortSlot)].appendRow(row, turnCacheWrite: turnCW, rare: rare)
                bSurfaceMask |= (UInt8(1) << row.surfaceSlot); bSurfaces[Int(row.surfaceSlot)].appendRow(row, turnCacheWrite: turnCW, rare: rare)
                let bm = internLocal(slot: row.modelSlot, map: &bModelToLocal, items: &bModels) { ModelAccumulator(modelSlot: row.modelSlot) }; bModels[bm].appendRow(row, rare: rare, catalogs: catalogs, collectTTFT: false)
                var bs = Int(bSessToLocal[Int(row.sessionSlot)]); if bs < 0 { bs = bSessions.count; bSessToLocal[Int(row.sessionSlot)] = Int32(bs); bSessions.append(SessionTreeAccumulator(sessionSlot: row.sessionSlot)); bSessMasks.append(0) }
                let sBit = UInt8(1) << min(row.surfaceSlot, 4); bSessMasks[bs] |= sBit; let rawSub = Int(row.subagentSlot)
                if rawSub >= 0 {
                    var bsub = Int(bSubToLocal[rawSub]); if bsub < 0 { bsub = bSubagents.count; bSubToLocal[rawSub] = Int32(bsub); bSubagents.append(SubagentAccumulator(subagentSlot: row.subagentSlot)); bSubMasks.append(0) }
                    bSubMasks[bsub] |= sBit; bSubagents[bsub].appendRow(row, rare: rare, catalogs: catalogs)
                }
                bSessions[bs].appendRow(recordIndex: Int32(i), row: row, isSubagent: rawSub >= 0, rare: rare, catalogs: catalogs, collectStep: false)
            }
            flushBlock(endRow: rebuildEnd)
        }
        let hasReuse = (incrementalReuse != nil && firstReuseIdx < incrementalReuse!.previous.blocks.count)
        if let reuse = incrementalReuse, hasReuse {
            let pb = reuse.previous.blocks, shift = Int32(reuse.tailShift), prevN = reuse.previous.modelSlot.count
            let prevStart = rebuildEnd - reuse.tailShift, patches = reuse.speedPatches
            var pCur = 0; while pCur < patches.count && Int(patches[pCur].newRowIdx) < rebuildEnd { pCur += 1 }
            for bIdx in firstReuseIdx..<pb.count {
                var blk = pb[bIdx]; blk.startRow += shift; blk.endRow += shift; var needRecount = false
                while pCur < patches.count && patches[pCur].newRowIdx < blk.endRow {
                    let p = patches[pCur]; pCur += 1
                    if !blk.scalar.applySpeedPatch(p) { needRecount = true }
                    for mi in blk.models.indices where blk.models[mi].modelSlot == p.modelSlot { if !blk.models[mi].applySpeedPatch(p) { needRecount = true }; break }
                }
                if needRecount {
                    blk.scalar.overallDecodeOutputSum = 0; blk.scalar.overallDecodeStreamingMsSum = 0; blk.scalar.overallE2EOutputSum = 0; blk.scalar.overallE2ETotalMsSum = 0
                    for mi in blk.models.indices { blk.models[mi].decodeOutputSum = 0; blk.models[mi].decodeStreamingMsSum = 0; blk.models[mi].speedSampleCount = 0; blk.models[mi].e2eOutputSum = 0; blk.models[mi].e2eTotalMsSum = 0; blk.models[mi].estSpeedSampleCount = 0 }
                    for ri in Int(blk.startRow)..<Int(blk.endRow) {
                        let rw = rows[ri]
                        if rw.qualifiedStreamingMs >= 0 { satAdd(&blk.scalar.overallDecodeOutputSum, max(0, rw.outputTokens - 1)); satAdd(&blk.scalar.overallDecodeStreamingMsSum, rw.qualifiedStreamingMs) }
                        if rw.qualifiedE2EDurationMs > 0 { satAdd(&blk.scalar.overallE2EOutputSum, rw.outputTokens); satAdd(&blk.scalar.overallE2ETotalMsSum, rw.qualifiedE2EDurationMs) }
                        for mi in blk.models.indices where blk.models[mi].modelSlot == rw.modelSlot {
                            if rw.qualifiedStreamingMs >= 0 { satAdd(&blk.models[mi].decodeOutputSum, max(0, rw.outputTokens - 1)); satAdd(&blk.models[mi].decodeStreamingMsSum, rw.qualifiedStreamingMs); blk.models[mi].speedSampleCount += 1 }
                            if rw.qualifiedE2EDurationMs > 0 { satAdd(&blk.models[mi].e2eOutputSum, rw.outputTokens); satAdd(&blk.models[mi].e2eTotalMsSum, rw.qualifiedE2EDurationMs); blk.models[mi].estSpeedSampleCount += 1 }
                            break
                        }
                    }
                }
                blocks.append(blk)
            }
            if rebuildEnd < n { mSlotCol.replaceSubrange(rebuildEnd..<n, with: reuse.previous.modelSlot[prevStart..<prevN]); ttftCol.replaceSubrange(rebuildEnd..<n, with: reuse.previous.ttftMs[prevStart..<prevN]) }
            let pr = reuse.previous.rareRecordIndices; if !pr.isEmpty { let rLo = lowerBoundInt32(pr, lo: 0, hi: pr.count, target: Int32(prevStart)); for r in rLo..<pr.count { rareRecordIndices.append(pr[r] + shift) } }
            let prevOff = reuse.previous.sessionStepOffsets; for s in 0..<(prevOff.count - 1) { sessCounts[s] += (prevOff[s + 1] - prevOff[s]) }
            for bIdx in 0..<firstReuseIdx { for sa in pb[bIdx].sessions { sessCounts[Int(sa.sessionSlot)] -= Int32(sa.rootRequestCount + sa.subagentRequestCount) } }
        }
        var prefixSums = [ScalarBlockSum()]; prefixSums.reserveCapacity(blocks.count + 1); var running = ScalarBlockSum(), prefixHasOverflow = false
        for block in blocks { if running.addChecked(block.scalar) { prefixHasOverflow = true }; prefixSums.append(running) }
        var stepOffsets = [Int32](repeating: 0, count: catalogs.sessions.count + 1), cum: Int32 = 0
        for s in 0..<catalogs.sessions.count { stepOffsets[s] = cum; cum += sessCounts[s] }; stepOffsets[catalogs.sessions.count] = cum
        var writeOff = stepOffsets, stepIndices = [Int32](repeating: 0, count: n)
        if let reuse = incrementalReuse, hasReuse {
            let prevOff = reuse.previous.sessionStepOffsets, prevIdxArr = reuse.previous.sessionStepIndices, prevStart = Int32(rebuildEnd - reuse.tailShift), shift = Int32(reuse.tailShift)
            for i in 0..<rebuildEnd { let s = Int(rows[i].sessionSlot); stepIndices[Int(writeOff[s])] = Int32(i); writeOff[s] += 1 }
            for s in 0..<(prevOff.count - 1) {
                let pLo = Int(prevOff[s]), pHi = Int(prevOff[s + 1]); guard pLo < pHi else { continue }
                let startPos = prevIdxArr[pLo] < prevStart ? lowerBoundInt32(prevIdxArr, lo: pLo, hi: pHi, target: prevStart) : pLo
                var wp = Int(writeOff[s]); for p in startPos..<pHi { stepIndices[wp] = prevIdxArr[p] + shift; wp += 1 }; writeOff[s] = Int32(wp)
            }
        } else {
            for i in 0..<n { let s = Int(rows[i].sessionSlot); stepIndices[Int(writeOff[s])] = Int32(i); writeOff[s] += 1 }
        }
        return QueryAccelerator(blocks: blocks, prefixSums: prefixSums, prefixHasOverflow: prefixHasOverflow, rareRecordIndices: rareRecordIndices, sessionStepOffsets: stepOffsets, sessionStepIndices: stepIndices, modelSlot: mSlotCol, ttftMs: ttftCol)
    }

    internal struct AggregationState {
        var collectHourlyBuckets: Bool; let catalogs: SlotCatalogs; let accelerator: QueryAccelerator?; var coveredRange: Range<Int>? = nil
        var modelSlotToLocal, daySlotToLocal, hourSlotToLocal, sessionSlotToLocal, subagentSlotToLocal: [Int32]
        var s = ScalarBlockSum()
        var freshInputUSD = FastDecimalSum(), outputUSD = FastDecimalSum(), cacheReadUSD = FastDecimalSum(), cacheWriteUSD = FastDecimalSum(), longContextSurchargeUSD = FastDecimalSum()
        var overallTTFTSamples: [Int64] = []
        var models: [ModelAccumulator] = [], days: [DailyAccumulator] = [], hours: [HourlyAccumulator] = [], sessions: [SessionTreeAccumulator] = [], subagents: [SubagentAccumulator] = []
        var effortBuckets = [EffortAccumulator](repeating: EffortAccumulator(), count: 5), surfaceBuckets = [SurfaceAccumulator](repeating: SurfaceAccumulator(), count: 5)
        var matrixCells = [MatrixCellAccumulator](repeating: MatrixCellAccumulator(), count: 168)
        var sessionSurfaceMasks: [UInt8] = [], subagentSurfaceMasks: [UInt8] = []

        init(includeHourlyBuckets: Bool = false, catalogs: SlotCatalogs = .empty, accelerator: QueryAccelerator? = nil) {
            self.collectHourlyBuckets = includeHourlyBuckets; self.catalogs = catalogs; self.accelerator = accelerator
            self.modelSlotToLocal = [Int32](repeating: -1, count: catalogs.models.count)
            self.daySlotToLocal = [Int32](repeating: -1, count: catalogs.days.count)
            self.hourSlotToLocal = includeHourlyBuckets ? [Int32](repeating: -1, count: catalogs.hours.count) : []
            self.sessionSlotToLocal = [Int32](repeating: -1, count: catalogs.sessions.count)
            self.subagentSlotToLocal = [Int32](repeating: -1, count: catalogs.subagents.count)
        }

        mutating func stopCollectingHourlyBuckets() { collectHourlyBuckets = false; hours.removeAll(keepingCapacity: false); hourSlotToLocal.removeAll(keepingCapacity: false) }

        private mutating func addScalar(_ r: ScalarBlockSum) {
            s.addSaturating(r)
            freshInputUSD.addPico(r.freshInputPico); outputUSD.addPico(r.outputPico)
            cacheReadUSD.addPico(r.cacheReadPico); cacheWriteUSD.addPico(r.cacheWritePico); longContextSurchargeUSD.addPico(r.longContextSurchargePico)
        }

        mutating func appendRange(_ range: Range<Int>, accelerator: QueryAccelerator, rows: [PreparedTurnRow]) {
            guard !range.isEmpty else { return }
            coveredRange = (coveredRange.map { $0.upperBound == range.lowerBound ? ($0.lowerBound..<range.upperBound) : range }) ?? range
            let lo = range.lowerBound, hi = range.upperBound, blocks = accelerator.blocks
            var bLo = 0, bHi = blocks.count
            while bLo < bHi { let m = bLo + (bHi - bLo) / 2; if Int(blocks[m].endRow) <= lo { bLo = m + 1 } else { bHi = m } }
            var fullStart = bLo; if fullStart < blocks.count && Int(blocks[fullStart].startRow) < lo { fullStart += 1 }
            var bEnd = fullStart, bR = blocks.count
            while bEnd < bR { let m = bEnd + (bR - bEnd) / 2; if Int(blocks[m].endRow) <= hi { bEnd = m + 1 } else { bR = m } }

            if fullStart >= bEnd {
                for i in lo..<hi { append(recordIndex: i, row: rows[i], collectTTFT: false, collectStep: false) }
            } else {
                let interiorLo = Int(blocks[fullStart].startRow), interiorHi = Int(blocks[bEnd - 1].endRow)
                for i in lo..<interiorLo { append(recordIndex: i, row: rows[i], collectTTFT: false, collectStep: false) }
                if !accelerator.prefixHasOverflow { addScalar(accelerator.prefixSums[bEnd].subtracting(accelerator.prefixSums[fullStart])) }
                if !accelerator.rareRecordIndices.isEmpty {
                    let rares = accelerator.rareRecordIndices
                    let rLo = UsageAggregator.lowerBoundInt32(rares, lo: 0, hi: rares.count, target: Int32(interiorLo))
                    let rHi = UsageAggregator.lowerBoundInt32(rares, lo: rLo, hi: rares.count, target: Int32(interiorHi))
                    for rIdx in rLo..<rHi {
                        let recI = Int(rares[rIdx])
                        if let rare = catalogs.rareDecimalsByRecordIndex[recI] {
                            freshInputUSD.addExact(rare.inputUSD); outputUSD.addExact(rare.outputUSD)
                            cacheReadUSD.addExact(rare.cacheReadUSD); cacheWriteUSD.addExact(rare.cacheWriteUSD)
                            if rows[recI].usedAboveThreshold { longContextSurchargeUSD.addExact(rare.longContextSurchargeUSD) }
                        }
                    }
                }
                for b in fullStart..<bEnd {
                    let block = blocks[b]
                    if accelerator.prefixHasOverflow { addScalar(block.scalar) }
                    for dB in block.days {
                        let dl = UsageAggregator.internLocal(slot: dB.slot, map: &daySlotToLocal, items: &days) { DailyAccumulator(daySlot: dB.slot) }
                        days[dl].merge(dB)
                    }
                    if collectHourlyBuckets {
                        for hB in block.hours {
                            let hl = UsageAggregator.internLocal(slot: hB.slot, map: &hourSlotToLocal, items: &hours) { HourlyAccumulator(hourSlot: hB.slot) }
                            hours[hl].merge(hB)
                        }
                    }
                    for mc in block.matrixCells { matrixCells[Int(mc.cellIdx)].merge(mc.acc) }
                    for e in block.effortBuckets { effortBuckets[Int(e.slot)].merge(e.acc) }
                    for sv in block.surfaceBuckets { surfaceBuckets[Int(sv.slot)].merge(sv.acc) }
                    for mAcc in block.models {
                        let mr = Int(mAcc.modelSlot), ml = Int(modelSlotToLocal[mr])
                        if ml < 0 { modelSlotToLocal[mr] = Int32(models.count); models.append(mAcc) } else { models[ml].merge(mAcc, catalogs: catalogs) }
                    }
                    for sIdx in block.sessions.indices {
                        let sAcc = block.sessions[sIdx], sr = Int(sAcc.sessionSlot), sl = Int(sessionSlotToLocal[sr])
                        if sl < 0 { sessionSlotToLocal[sr] = Int32(sessions.count); sessions.append(sAcc); sessionSurfaceMasks.append(block.sessionSurfaceMasks[sIdx]) }
                        else { sessions[sl].merge(sAcc, catalogs: catalogs); sessionSurfaceMasks[sl] |= block.sessionSurfaceMasks[sIdx] }
                    }
                    for subIdx in block.subagents.indices {
                        let subAcc = block.subagents[subIdx], sr = Int(subAcc.subagentSlot); var sl = Int(subagentSlotToLocal[sr])
                        if sl < 0 {
                            sl = subagents.count; subagentSlotToLocal[sr] = Int32(sl); subagents.append(subAcc); subagentSurfaceMasks.append(block.subagentSurfaceMasks[subIdx])
                            sessions[Int(sessionSlotToLocal[Int(catalogs.subagents[sr].sessionSlot)])].subagentLocalIndices.append(Int32(sl))
                        } else { subagents[sl].merge(subAcc, catalogs: catalogs); subagentSurfaceMasks[sl] |= block.subagentSurfaceMasks[subIdx] }
                    }
                }
                for i in interiorHi..<hi { append(recordIndex: i, row: rows[i], collectTTFT: false, collectStep: false) }
            }
            if fullStart < bEnd {
                var ttftEst = 0; for b in fullStart..<bEnd { ttftEst += Int(blocks[b].ttftCount) }
                if ttftEst > 0 { overallTTFTSamples.reserveCapacity(overallTTFTSamples.count + ttftEst) }
            }
            for i in lo..<hi {
                let t = accelerator.ttftMs[i]; if t >= 0 { overallTTFTSamples.append(t); models[Int(modelSlotToLocal[Int(accelerator.modelSlot[i])])].ttftSamples.append(t) }
            }
        }

        mutating func append(recordIndex: Int, requestIndex: Int? = nil, row: PreparedTurnRow, collectTTFT: Bool = true, collectStep: Bool = true) {
            let turnCW = UsageTokenLimits.saturatingAdd(row.cacheWrite5mTokens, row.cacheWrite1hTokens)
            let rare = row.hasRareDecimalFallback ? catalogs.rareDecimalsByRecordIndex[recordIndex] : nil
            s.appendTurn(row, collectPicos: false)
            if row.isPriced {
                if let rare {
                    freshInputUSD.addExact(rare.inputUSD); outputUSD.addExact(rare.outputUSD); cacheReadUSD.addExact(rare.cacheReadUSD); cacheWriteUSD.addExact(rare.cacheWriteUSD)
                    if row.usedAboveThreshold { longContextSurchargeUSD.addExact(rare.longContextSurchargeUSD) }
                } else {
                    freshInputUSD.addPico(row.inputCostPico); outputUSD.addPico(row.outputCostPico); cacheReadUSD.addPico(row.cacheReadCostPico); cacheWriteUSD.addPico(row.cacheWriteCostPico)
                    if row.usedAboveThreshold { longContextSurchargeUSD.addPico(row.longContextSurchargePico) }
                }
            }
            if collectTTFT && row.ttftMs >= 0 { overallTTFTSamples.append(row.ttftMs) }

            let ml = UsageAggregator.internLocal(slot: row.modelSlot, map: &modelSlotToLocal, items: &models) { ModelAccumulator(modelSlot: row.modelSlot) }
            models[ml].appendRow(row, rare: rare, catalogs: catalogs, collectTTFT: collectTTFT)
            if row.daySlot >= 0 {
                let dl = UsageAggregator.internLocal(slot: row.daySlot, map: &daySlotToLocal, items: &days) { DailyAccumulator(daySlot: row.daySlot) }
                days[dl].appendRow(row, turnCacheWrite: turnCW, rare: rare)
            }
            if collectHourlyBuckets && row.hourSlot >= 0 {
                let hl = UsageAggregator.internLocal(slot: row.hourSlot, map: &hourSlotToLocal, items: &hours) { HourlyAccumulator(hourSlot: row.hourSlot) }
                hours[hl].appendRow(row, turnCacheWrite: turnCW, rare: rare)
            }
            let sr = Int(row.sessionSlot); var sl = Int(sessionSlotToLocal[sr])
            if sl < 0 { sl = sessions.count; sessionSlotToLocal[sr] = Int32(sl); sessions.append(SessionTreeAccumulator(sessionSlot: row.sessionSlot)); sessionSurfaceMasks.append(0) }
            let sBit = UInt8(1) << min(row.surfaceSlot, 4); sessionSurfaceMasks[sl] |= sBit
            let rawSub = Int(row.subagentSlot)
            if rawSub >= 0 {
                var subL = Int(subagentSlotToLocal[rawSub])
                if subL < 0 { subL = subagents.count; subagentSlotToLocal[rawSub] = Int32(subL); subagents.append(SubagentAccumulator(subagentSlot: row.subagentSlot)); subagentSurfaceMasks.append(0); sessions[sl].subagentLocalIndices.append(Int32(subL)) }
                subagentSurfaceMasks[subL] |= sBit; subagents[subL].appendRow(row, rare: rare, catalogs: catalogs)
            }
            sessions[sl].appendRow(recordIndex: Int32(requestIndex ?? recordIndex), row: row, isSubagent: rawSub >= 0, rare: rare, catalogs: catalogs, collectStep: collectStep)
            effortBuckets[Int(row.effortSlot)].appendRow(row, turnCacheWrite: turnCW, rare: rare)
            surfaceBuckets[Int(row.surfaceSlot)].appendRow(row, turnCacheWrite: turnCW, rare: rare)
            if row.hasTimestamp && row.localWeekdayMon0 < 7 && row.localHour < 24 { matrixCells[Int(row.localWeekdayMon0) * 24 + Int(row.localHour)].appendRow(row, rare: rare) }
        }

        func finalize(
            timeRange: UsageTimeRange, cutoffDate: Date? = nil, windowEndExclusive: Date? = nil, trendPaddingWindow: TrendPaddingWindow? = nil,
            now: Date, requests: [UsageRequestRecord], allRecords: [UsageRequestRecord], allRows: [UsageAggregator.PreparedTurnRow],
            precomputedBurnRate: UsageBurnRateState? = nil, precomputedBurnRateDetail: UsageBurnRateDetail? = nil,
            precomputedHistoricalRhythm: UsageHistoricalRhythmSnapshot? = nil, previousCalendarHeatmap: UsageCalendarHeatmapSnapshot? = nil
        ) -> UsageAggregateSnapshot {
            var ovEligRead: Int64 = 0, ovEligPrompt: Int64 = 0, totalCostSum = FastDecimalSum()
            var summaries: [ModelUsageSummary] = []; summaries.reserveCapacity(models.count)
            for acc in models {
                let slotInfo = catalogs.models[Int(acc.modelSlot)]; if acc.pricedRequestCount > 0 { totalCostSum.add(acc.totalCostUSD) }
                let gp = UsageTokenLimits.saturatingAdd(UsageTokenLimits.saturatingAdd(acc.inputTokens, acc.cacheReadTokens), UsageTokenLimits.saturatingAdd(acc.cacheWrite5mTokens, acc.cacheWrite1hTokens))
                let chr: Double? = ((slotInfo.supportsCaching || acc.hasCacheActivity || acc.hasExplicitCacheFields) && gp > 0) ? Double(acc.cacheReadTokens) / Double(gp) : nil
                if chr != nil { ovEligRead = UsageTokenLimits.saturatingAdd(ovEligRead, acc.cacheReadTokens); ovEligPrompt = UsageTokenLimits.saturatingAdd(ovEligPrompt, gp) }
                let e2e = acc.e2eTotalMsSum > 0 ? Double(acc.e2eOutputSum) / (Double(acc.e2eTotalMsSum) / 1_000.0) : nil
                let disp = acc.minResolvedDisplaySlot >= 0 ? catalogs.displayNames[Int(acc.minResolvedDisplaySlot)] : (acc.minRequestDisplaySlot >= 0 ? catalogs.displayNames[Int(acc.minRequestDisplaySlot)] : slotInfo.defaultDisplayName)
                summaries.append(ModelUsageSummary(
                    canonicalFamilyID: slotInfo.canonicalFamilyID, displayName: disp, providerID: acc.minResolvedProviderSlot >= 0 ? catalogs.providerIDs[Int(acc.minResolvedProviderSlot)] : slotInfo.defaultProviderID,
                    requestCount: acc.requestCount, inputTokens: acc.inputTokens, outputTokens: acc.outputTokens, thinkingTokens: acc.thinkingTokens, cacheReadTokens: acc.cacheReadTokens, cacheWrite5mTokens: acc.cacheWrite5mTokens, cacheWrite1hTokens: acc.cacheWrite1hTokens,
                    cacheHitRate: chr, decodeTokensPerSecond: acc.decodeStreamingMsSum > 0 ? Double(acc.decodeOutputSum) / (Double(acc.decodeStreamingMsSum) / 1_000.0) : nil, e2eTokensPerSecond: e2e, estimatedTokensPerSecond: e2e, medianTTFTMs: UsageAggregator.exactMedian(of: acc.ttftSamples),
                    speedSampleCount: acc.speedSampleCount, estimatedSpeedSampleCount: acc.estSpeedSampleCount, ttftSampleCount: acc.ttftSamples.count, totalCostUSD: acc.pricedRequestCount > 0 ? acc.totalCostUSD.toDecimal() : nil, pricedRequestCount: acc.pricedRequestCount, unpricedRequestCount: acc.unpricedRequestCount,
                    costProvenance: UsageAggregator.summarizeProvenance(pricedCount: acc.pricedRequestCount, tierMask: acc.tierMask), latestPricedTimestamp: acc.hasLatestPricedTimestamp ? Date(timeIntervalSinceReferenceDate: acc.latestPricedTimestampRef) : nil
                ))
            }
            let totalCostUSD = totalCostSum.toDecimal(), sortedModels = UsageAggregator.sortModels(summaries, by: .costDescending)
            let sortedDayAccs = days.sorted { catalogs.days[Int($0.daySlot)].civilDayNumber < catalogs.days[Int($1.daySlot)].civilDayNumber }
            var activeDailyBuckets: [DailyUsageBucket] = [], activeDayCivs: [Int64] = []; activeDailyBuckets.reserveCapacity(sortedDayAccs.count); activeDayCivs.reserveCapacity(sortedDayAccs.count)
            for acc in sortedDayAccs {
                let info = catalogs.days[Int(acc.daySlot)]; activeDayCivs.append(info.civilDayNumber)
                activeDailyBuckets.append(DailyUsageBucket(dayKey: info.dayKey, dayStart: info.dayStart, requestCount: acc.requestCount, inputTokens: acc.inputTokens, outputTokens: acc.outputTokens, cacheReadTokens: acc.cacheReadTokens, cacheWriteTokens: acc.cacheWriteTokens, totalTokens: acc.totalTokens, totalCostUSD: acc.totalCostUSD.toDecimal(), pricedRequestCount: acc.pricedRequestCount, unpricedRequestCount: acc.unpricedRequestCount, longContextRequestCount: acc.longContextRequestCount))
            }
            let dailyBuckets: [DailyUsageBucket]
            if case .daily(let padS, let padE) = trendPaddingWindow, !activeDailyBuckets.isEmpty {
                var padded: [DailyUsageBucket] = []; padded.reserveCapacity(activeDailyBuckets.count + 32)
                var cur = catalogs.calendar.startOfDay(for: padS), endD = catalogs.calendar.startOfDay(for: padE), steps = 0, aIdx = 0
                while cur <= endD && steps < 1_830 {
                    let (curCiv, key) = UsageAggregator.todayCivilComponents(for: cur, calendar: catalogs.calendar)
                    while aIdx < activeDailyBuckets.count && activeDayCivs[aIdx] < curCiv { padded.append(activeDailyBuckets[aIdx]); aIdx += 1 }
                    if aIdx < activeDailyBuckets.count && activeDayCivs[aIdx] == curCiv { padded.append(activeDailyBuckets[aIdx]); aIdx += 1 }
                    else { padded.append(DailyUsageBucket(dayKey: key, dayStart: cur, requestCount: 0, inputTokens: 0, outputTokens: 0, cacheReadTokens: 0, cacheWriteTokens: 0, totalTokens: 0, totalCostUSD: .zero, pricedRequestCount: 0, unpricedRequestCount: 0, longContextRequestCount: 0)) }
                    guard let nxt = catalogs.calendar.date(byAdding: .day, value: 1, to: cur), nxt > cur else { break }; cur = nxt; steps += 1
                }
                while aIdx < activeDailyBuckets.count { padded.append(activeDailyBuckets[aIdx]); aIdx += 1 }; dailyBuckets = padded
            } else { dailyBuckets = activeDailyBuckets }

            var hourlyBuckets: [HourlyUsageBucket] = []
            if collectHourlyBuckets {
                var hourlyByKey: [String: HourlyUsageBucket] = [:]; hourlyByKey.reserveCapacity(hours.count + 48)
                for acc in hours {
                    let info = catalogs.hours[Int(acc.hourSlot)]
                    hourlyByKey[info.hourKey] = HourlyUsageBucket(hourKey: info.hourKey, hourStart: info.hourStart, hourOfDay: info.hourOfDay, requestCount: acc.requestCount, inputTokens: acc.inputTokens, outputTokens: acc.outputTokens, cacheReadTokens: acc.cacheReadTokens, cacheWriteTokens: acc.cacheWriteTokens, totalTokens: acc.totalTokens, totalCostUSD: acc.totalCostUSD.toDecimal(), pricedRequestCount: acc.pricedRequestCount, unpricedRequestCount: acc.unpricedRequestCount, longContextRequestCount: acc.longContextRequestCount)
                }
                if case .hourly(let padS, let padE) = trendPaddingWindow, !hours.isEmpty {
                    var dkc = DayKeyCache(calendar: catalogs.calendar), cur = catalogs.calendar.dateInterval(of: .hour, for: padS)?.start ?? padS, steps = 0
                    while cur <= padE && steps < 96 {
                        let tb = dkc.dayAndHourInfo(for: cur)
                        if hourlyByKey[tb.hourKey] == nil { hourlyByKey[tb.hourKey] = HourlyUsageBucket(hourKey: tb.hourKey, hourStart: tb.hourStart, hourOfDay: tb.hourOfDay, requestCount: 0, inputTokens: 0, outputTokens: 0, cacheReadTokens: 0, cacheWriteTokens: 0, totalTokens: 0, totalCostUSD: .zero, pricedRequestCount: 0, unpricedRequestCount: 0, longContextRequestCount: 0) }
                        cur = cur.addingTimeInterval(3_600); steps += 1
                    }
                }
                hourlyBuckets = hourlyByKey.values.sorted { $0.hourKey < $1.hourKey }
            }

            let ovE2ETPS: Double? = s.overallE2ETotalMsSum > 0 ? Double(s.overallE2EOutputSum) / (Double(s.overallE2ETotalMsSum) / 1_000.0) : nil
            let stepCache: ([UsageSessionStepPoint], [UInt8])? = if let accel = accelerator, let wr = coveredRange {
                accel.cachedStepPointsIfReady() ?? (((wr.upperBound - wr.lowerBound) > max(1_024, allRows.count >> 2)) ? accel.stepPointsAndFlags(records: allRecords, rows: allRows, catalogs: catalogs) : nil)
            } else { nil }
            struct SessionSortKey { let localIdx: Int32, cost: FastDecimalSum, totalTokens: Int64, hasActivity: Bool, lastActivityRef: Double, rootID: String }
            var sessKeys: [SessionSortKey] = []; sessKeys.reserveCapacity(sessions.count)
            for idx in sessions.indices {
                let acc = sessions[idx]; var tc = acc.rootCostUSD; if !acc.subagentCostUSD.isZero { tc.add(acc.subagentCostUSD) }
                sessKeys.append(SessionSortKey(localIdx: Int32(idx), cost: tc, totalTokens: acc.totalTokens, hasActivity: acc.hasTimestamp, lastActivityRef: acc.lastActivityAtRef, rootID: catalogs.sessions[Int(acc.sessionSlot)].rootConversationID))
            }
            sessKeys.sort {
                let cmp = $0.cost.compareCost(to: $1.cost); if cmp != .orderedSame { return cmp == .orderedDescending }
                if $0.totalTokens != $1.totalTokens { return $0.totalTokens > $1.totalTokens }
                if $0.hasActivity != $1.hasActivity { return $0.hasActivity }; if $0.hasActivity && $0.lastActivityRef != $1.lastActivityRef { return $0.lastActivityRef > $1.lastActivityRef }
                return $0.rootID < $1.rootID
            }

            var finSess: [UsageSessionTreeSummary] = []; finSess.reserveCapacity(sessions.count)
            var wsToLoc = [Int32](repeating: -1, count: catalogs.workspaces.count), wsAccs: [WorkspaceAccumulator] = []; wsAccs.reserveCapacity(min(catalogs.workspaces.count, sessions.count))
            var totSavingsSum = FastDecimalSum(), totRootSum = FastDecimalSum(), totSubSum = FastDecimalSum(), totSubCount = 0

            for sk in sessKeys {
                let acc = sessions[Int(sk.localIdx)]
                totSavingsSum.add(acc.cacheNetSavingsUSD); totRootSum.add(acc.rootCostUSD); totSubSum.add(acc.subagentCostUSD)
                let sInfo = catalogs.sessions[Int(acc.sessionSlot)], wsInfo = catalogs.workspaces[Int(sInfo.workspaceSlot)]
                let rootDec = acc.rootCostUSD.toDecimal(), subDec = acc.subagentCostUSD.toDecimal(), totSessDec = acc.subagentCostUSD.isZero ? rootDec : (rootDec + subDec)
                let totCostD = sk.cost.toDoubleFast(), rootCostD = acc.subagentCostUSD.isZero ? totCostD : acc.rootCostUSD.toDoubleFast(), subCostD = acc.subagentCostUSD.isZero ? 0.0 : acc.subagentCostUSD.toDoubleFast()
                let reqCnt = acc.rootRequestCount + acc.subagentRequestCount, ordModels = acc.orderedModels(totalCost: totSessDec, catalogs: catalogs)
                var nameMap: [String: String]? = nil, sortedSubs: [UsageSubagentNode] = []
                if !acc.subagentLocalIndices.isEmpty {
                    let needNameMap = (accelerator == nil || coveredRange == nil)
                    let subCount = acc.subagentLocalIndices.count; var nm: [String: String] = needNameMap ? Dictionary(minimumCapacity: subCount) : [:]
                    let sortedSubIdx = subCount > 1 ? acc.subagentLocalIndices.sorted { a, b in
                        let sa = subagents[Int(a)], sb = subagents[Int(b)], cmp = sa.totalCostUSD.compareCost(to: sb.totalCostUSD); if cmp != .orderedSame { return cmp == .orderedDescending }
                        if sa.totalTokens != sb.totalTokens { return sa.totalTokens > sb.totalTokens }
                        let ia = catalogs.subagents[Int(sa.subagentSlot)], ib = catalogs.subagents[Int(sb.subagentSlot)]
                        return ia.nestingDepth != ib.nestingDepth ? (ia.nestingDepth < ib.nestingDepth) : (ia.conversationID < ib.conversationID)
                    } : acc.subagentLocalIndices
                    sortedSubs.reserveCapacity(subCount)
                    for li in sortedSubIdx {
                        let sub = subagents[Int(li)], si = catalogs.subagents[Int(sub.subagentSlot)]; if needNameMap { nm[si.conversationID] = si.agentName }
                        let sc = sub.totalCostUSD.toDecimal()
                        sortedSubs.append(UsageSubagentNode(conversationID: si.conversationID, agentName: si.agentName, nestingDepth: si.nestingDepth, requestCount: sub.requestCount, totalTokens: sub.totalTokens, totalCostUSD: sc, cacheHitRate: sub.cacheEligiblePromptTokens > 0 ? Double(sub.cacheEligibleReadTokens) / Double(sub.cacheEligiblePromptTokens) : nil, modelsUsed: sub.orderedModels(totalCost: sc, catalogs: catalogs).map { catalogs.displayNames[Int($0.displaySlot)] }))
                    }
                    if needNameMap { nameMap = nm }
                }

                var sortedSteps: [UsageSessionStepPoint]
                if let (pts, needsSort) = stepCache, let accel = accelerator, let wr = coveredRange {
                    let ss = Int(acc.sessionSlot), sLo = Int(accel.sessionStepOffsets[ss]), sHi = Int(accel.sessionStepOffsets[ss + 1])
                    let mirrorLo: Int, mirrorHi: Int
                    if wr.lowerBound == 0 && wr.upperBound == allRecords.count { mirrorLo = sLo; mirrorHi = sHi }
                    else {
                        let subLo = UsageAggregator.lowerBoundInt32(accel.sessionStepIndices, lo: sLo, hi: sHi, target: Int32(wr.lowerBound)), subHi = UsageAggregator.lowerBoundInt32(accel.sessionStepIndices, lo: subLo, hi: sHi, target: Int32(wr.upperBound))
                        mirrorLo = sLo + (sHi - subHi); mirrorHi = sLo + (sHi - subLo)
                    }
                    sortedSteps = Array(pts[mirrorLo..<mirrorHi]); if needsSort[ss] != 0 { sortedSteps.sort(by: UsageAggregator.isStepChronologicallyBefore) }
                } else if let accel = accelerator, let wr = coveredRange {
                    let ss = Int(acc.sessionSlot), sLo = Int(accel.sessionStepOffsets[ss]), sHi = Int(accel.sessionStepOffsets[ss + 1])
                    let subLo = UsageAggregator.lowerBoundInt32(accel.sessionStepIndices, lo: sLo, hi: sHi, target: Int32(wr.lowerBound)), subHi = UsageAggregator.lowerBoundInt32(accel.sessionStepIndices, lo: subLo, hi: sHi, target: Int32(wr.upperBound))
                    sortedSteps = []; sortedSteps.reserveCapacity(subHi - subLo); var isMono = true, k = subHi - 1
                    while k >= subLo {
                        let ri = Int(accel.sessionStepIndices[k]), r = allRecords[ri], subIdx = Int(allRows[ri].subagentSlot), isSub = subIdx >= 0
                        let pt = UsageSessionStepPoint(conversationID: r.turnKey.conversationID, stepIndex: r.turnKey.stepIndex, timestamp: r.timestamp, totalPromptTokens: r.totalPromptTokens, outputTokens: r.outputTokens, costUSD: r.costBreakdown.totalUSD ?? .zero, cacheHitRate: r.cacheHitRate, usedAboveThreshold: r.costBreakdown.usedAboveThresholdRates, modelDisplayName: r.displayName, isSubagent: isSub, agentName: isSub ? catalogs.subagents[subIdx].agentName : nil)
                        if isMono, let prev = sortedSteps.last, UsageAggregator.isStepChronologicallyBefore(pt, prev) { isMono = false }; sortedSteps.append(pt); k -= 1
                    }
                    if !isMono { sortedSteps.sort(by: UsageAggregator.isStepChronologicallyBefore) }
                } else {
                    sortedSteps = []; sortedSteps.reserveCapacity(acc.stepRecordIndices.count); var isMono = true, k = acc.stepRecordIndices.count - 1
                    while k >= 0 {
                        let r = requests[Int(acc.stepRecordIndices[k])], cID = r.turnKey.conversationID, isSub = (cID != sInfo.rootConversationID)
                        let pt = UsageSessionStepPoint(conversationID: cID, stepIndex: r.turnKey.stepIndex, timestamp: r.timestamp, totalPromptTokens: r.totalPromptTokens, outputTokens: r.outputTokens, costUSD: r.costBreakdown.totalUSD ?? .zero, cacheHitRate: r.cacheHitRate, usedAboveThreshold: r.costBreakdown.usedAboveThresholdRates, modelDisplayName: r.displayName, isSubagent: isSub, agentName: isSub ? nameMap?[cID] : nil)
                        if isMono, let prev = sortedSteps.last, UsageAggregator.isStepChronologicallyBefore(pt, prev) { isMono = false }; sortedSteps.append(pt); k -= 1
                    }
                    if !isMono { sortedSteps.sort(by: UsageAggregator.isStepChronologicallyBefore) }
                }

                totSubCount += sortedSubs.count
                finSess.append(UsageSessionTreeSummary(
                    rootConversationID: sInfo.rootConversationID, title: sInfo.title, workspaceName: wsInfo.displayName, workspacePath: wsInfo.canonicalPath, clientSurface: ConversationTreeResolver.resolveSurface(metaSurface: sInfo.metaClientSurface, rootVotes: acc.rootSurfaceVotes, allVotes: acc.allSurfaceVotes),
                    startedAt: acc.hasTimestamp ? Date(timeIntervalSinceReferenceDate: acc.startedAtRef) : nil, lastActivityAt: acc.hasTimestamp ? Date(timeIntervalSinceReferenceDate: acc.lastActivityAtRef) : nil, activeDurationSeconds: acc.hasTimestamp ? max(0, acc.lastActivityAtRef - acc.startedAtRef) : 0,
                    requestCount: reqCnt, rootRequestCount: acc.rootRequestCount, subagentCount: sortedSubs.count, subagentRequestCount: acc.subagentRequestCount, totalTokens: acc.totalTokens, totalPromptTokens: acc.totalPromptTokens, totalOutputTokens: acc.totalOutputTokens, totalThinkingTokens: acc.totalThinkingTokens,
                    cacheHitRate: acc.cacheEligiblePromptTokens > 0 ? Double(acc.cacheEligibleReadTokens) / Double(acc.cacheEligiblePromptTokens) : nil, totalCostUSD: totSessDec, rootCostUSD: rootDec, subagentCostUSD: subDec,
                    subagentCostShare: totCostD > 0 ? min(max(subCostD / totCostD, 0.0), 1.0) : 0.0, subagentAmplificationRatio: rootCostD > 0 ? (totCostD / rootCostD) : nil,
                    longContextRequestCount: acc.longContextRequestCount, firstLongContextStepIndex: acc.longContextRequestCount > 0 ? sortedSteps.first(where: \.usedAboveThreshold)?.stepIndex : nil,
                    maxPromptTokens: acc.maxPromptTokens, primaryModelFamilyID: ordModels.first.map { catalogs.models[Int($0.modelSlot)].canonicalFamilyID } ?? "unknown", primaryModelName: ordModels.first.map { catalogs.displayNames[Int($0.displaySlot)] } ?? "Unknown", modelsUsed: ordModels.map { catalogs.displayNames[Int($0.displaySlot)] },
                    subagents: sortedSubs, stepTrajectory: sortedSteps,
                    costAnatomy: UsageCostAnatomy(freshInputTokens: acc.freshInputTokens, freshInputCostUSD: acc.freshInputCostUSD.toDecimal(), cacheReadTokens: acc.cacheReadTokens, cacheReadCostUSD: acc.cacheReadCostUSD.toDecimal(), cacheWriteTokens: acc.cacheWriteTokens, cacheWriteCostUSD: acc.cacheWriteCostUSD.toDecimal(), outputTokens: acc.totalOutputTokens, outputCostUSD: acc.outputCostUSD.toDecimal(), thinkingTokens: acc.totalThinkingTokens, pricedFreshInputTokens: acc.pricedFreshInputTokens, pricedCacheReadTokens: acc.pricedCacheReadTokens, pricedCacheWriteTokens: acc.pricedCacheWriteTokens, pricedOutputTokens: acc.pricedOutputTokens, pricedThinkingTokens: acc.pricedThinkingTokens, pricedRequestCount: acc.pricedRequestCount, unpricedRequestCount: acc.unpricedRequestCount),
                    modelBreakdown: acc.orderedModelSlices(totalCost: totSessDec, totalCostDouble: totCostD, catalogs: catalogs), cacheWriteTokens: acc.cacheWriteTokens, freshInputTokens: acc.freshInputTokens, thinkingTokens: acc.totalThinkingTokens, pricedRequestCount: acc.pricedRequestCount
                ))
                let rWs = Int(sInfo.workspaceSlot); var wl = Int(wsToLoc[rWs])
                if wl < 0 { wl = wsAccs.count; wsToLoc[rWs] = Int32(wl); wsAccs.append(WorkspaceAccumulator(workspaceSlot: sInfo.workspaceSlot)) }
                wsAccs[wl].appendSession(subagentCount: sortedSubs.count, requestCount: reqCnt, longContextRequestCount: acc.longContextRequestCount, pricedRequestCount: acc.pricedRequestCount, unpricedRequestCount: acc.unpricedRequestCount, totalTokens: acc.totalTokens, rootCost: acc.rootCostUSD, subagentCost: acc.subagentCostUSD, cacheNetSavings: acc.cacheNetSavingsUSD, cacheEligibleRead: acc.cacheEligibleReadTokens, cacheEligiblePrompt: acc.cacheEligiblePromptTokens, orderedModels: ordModels, catalogs: catalogs)
            }

            let freshInD = freshInputUSD.toDecimal(), outD = outputUSD.toDecimal(), crD = cacheReadUSD.toDecimal(), cwD = cacheWriteUSD.toDecimal()
            let totalCWAll = UsageTokenLimits.saturatingAdd(s.totalCacheWrite5mTokens, s.totalCacheWrite1hTokens), pricedCWAll = UsageTokenLimits.saturatingAdd(s.pricedCacheWrite5mTokens, s.pricedCacheWrite1hTokens)
            let ovTotCostD = totalCostSum.toDoubleFast(), ovRootD = totRootSum.toDoubleFast(), ovSubD = totSubSum.toDoubleFast()
            var maxPromptWin: Int64 = 0, peakSessID: String? = nil; for sess in finSess where sess.maxPromptTokens > maxPromptWin { maxPromptWin = sess.maxPromptTokens; peakSessID = sess.rootConversationID }

            let finOps = UsageFinOpsSummary(
                cacheNetSavingsUSD: totSavingsSum.toDecimal(), longContextSurchargeUSD: longContextSurchargeUSD.toDecimal(), longContextRequestCount: s.longContextRequestCount, longContextRequestShare: s.totalRequests > 0 ? Double(s.longContextRequestCount) / Double(s.totalRequests) : 0.0,
                thinkingTokens: s.totalThinkingTokens, visibleOutputTokens: max(Int64(0), s.totalOutputTokens - s.totalThinkingTokens), thinkingShareOfOutput: (s.thinkingReportedRequestCount > 0 && s.totalOutputTokens > 0) ? min(1.0, max(0.0, Double(s.totalThinkingTokens) / Double(s.totalOutputTokens))) : nil,
                freshInputUSD: freshInD, outputUSD: outD, cacheReadUSD: crD, cacheWriteUSD: cwD, pricingCoverage: UsagePricingCoverageState.derive(pricedCount: s.pricedRequests, unpricedCount: s.unpricedRequests),
                maxPromptTokens: maxPromptWin, peakPromptSessionID: peakSessID, totalSubagentCount: totSubCount, subagentCostShare: ovTotCostD > 0 ? min(max(ovSubD / ovTotCostD, 0.0), 1.0) : 0.0, subagentAmplificationRatio: ovRootD > 0 ? (ovTotCostD / ovRootD) : nil,
                thinkingReportedRequestCount: s.thinkingReportedRequestCount, pricedRequestCount: s.pricedRequests, unpricedRequestCount: s.unpricedRequests
            )
            let costAnatomy = UsageCostAnatomy(freshInputTokens: s.totalInputTokens, freshInputCostUSD: freshInD, cacheReadTokens: s.totalCacheReadTokens, cacheReadCostUSD: crD, cacheWriteTokens: totalCWAll, cacheWriteCostUSD: cwD, outputTokens: s.totalOutputTokens, outputCostUSD: outD, thinkingTokens: s.totalThinkingTokens, pricedFreshInputTokens: s.pricedInputTokens, pricedCacheReadTokens: s.pricedCacheReadTokens, pricedCacheWriteTokens: pricedCWAll, pricedOutputTokens: s.pricedOutputTokens, pricedThinkingTokens: s.pricedThinkingTokens, pricedRequestCount: s.pricedRequests, unpricedRequestCount: s.unpricedRequests)
            let wsSorted = wsAccs.sorted { l, r in
                let li = catalogs.workspaces[Int(l.workspaceSlot)], ri = catalogs.workspaces[Int(r.workspaceSlot)]
                if li.isUnassigned != ri.isUnassigned { return !li.isUnassigned }
                let cmp = l.totalCostUSD.compareCost(to: r.totalCostUSD); if cmp != .orderedSame { return cmp == .orderedDescending }
                if l.totalTokens != r.totalTokens { return l.totalTokens > r.totalTokens }
                let c = li.displayName.localizedCaseInsensitiveCompare(ri.displayName); return c != .orderedSame ? (c == .orderedAscending) : (li.workspaceID < ri.workspaceID)
            }
            let finWs = wsSorted.map { ws -> UsageWorkspaceSummary in
                let wi = catalogs.workspaces[Int(ws.workspaceSlot)]
                return UsageWorkspaceSummary(workspaceID: wi.workspaceID, displayName: wi.displayName, canonicalPath: wi.canonicalPath, isUnassigned: wi.isUnassigned, sessionCount: ws.sessionCount, subagentCount: ws.subagentCount, requestCount: ws.requestCount, totalTokens: ws.totalTokens, totalCostUSD: ws.totalCostUSD.toDecimal(), cacheHitRate: ws.cacheEligiblePromptTokens > 0 ? Double(ws.cacheEligibleReadTokens) / Double(ws.cacheEligiblePromptTokens) : nil, cacheNetSavingsUSD: ws.cacheNetSavingsUSD.toDecimal(), topModelName: ws.topModelDisplayName(catalogs: catalogs), costShare: ovTotCostD > 0 ? min(max(ws.totalCostUSD.toDoubleFast() / ovTotCostD, 0.0), 1.0) : 0.0, longContextRequestCount: ws.longContextRequestCount, pricedRequestCount: ws.pricedRequestCount, unpricedRequestCount: ws.unpricedRequestCount)
            }
            let totalTokensAll = UsageTokenLimits.saturatingAdd(UsageTokenLimits.saturatingAdd(UsageTokenLimits.saturatingAdd(s.totalInputTokens, s.totalCacheReadTokens), totalCWAll), s.totalOutputTokens)
            @inline(__always) func shares(for acc: EffortAccumulator) -> (costDec: Decimal, costShare: Double, tokenShare: Double, thinkingShare: Double?) {
                (acc.totalCostUSD.toDecimal(), ovTotCostD > 0 ? min(max(acc.totalCostUSD.toDoubleFast() / ovTotCostD, 0.0), 1.0) : 0.0, totalTokensAll > 0 ? min(max(Double(acc.totalTokens) / Double(totalTokensAll), 0.0), 1.0) : 0.0, (acc.thinkingReportedRequestCount > 0 && acc.outputTokens > 0) ? min(1.0, max(0.0, Double(acc.thinkingTokens) / Double(acc.outputTokens))) : nil)
            }
            var effortTiers: [UsageEffortSummary] = []; effortTiers.reserveCapacity(5)
            for slot in 0..<5 where effortBuckets[slot].requestCount > 0 {
                let acc = effortBuckets[slot], sh = shares(for: acc)
                effortTiers.append(UsageEffortSummary(tier: UsageEffortTier.fromSlotIndex(UInt8(slot)), requestCount: acc.requestCount, totalTokens: acc.totalTokens, inputTokens: acc.inputTokens, outputTokens: acc.outputTokens, thinkingTokens: acc.thinkingTokens, cacheReadTokens: acc.cacheReadTokens, cacheWriteTokens: acc.cacheWriteTokens, estimatedCostUSD: sh.costDec, cacheNetSavingsUSD: acc.cacheNetSavingsUSD.toDecimal(), costShare: sh.costShare, tokenShare: sh.tokenShare, thinkingShareOfOutput: sh.thinkingShare, longContextRequestCount: acc.longContextRequestCount, hasPricedTurns: acc.pricedRequestCount > 0, thinkingReportedRequestCount: acc.thinkingReportedRequestCount))
            }
            effortTiers.sort { if $0.estimatedCostUSD != $1.estimatedCostUSD { return $0.estimatedCostUSD > $1.estimatedCostUSD }; if $0.totalTokens != $1.totalTokens { return $0.totalTokens > $1.totalTokens }; return $0.tier.slotIndex < $1.tier.slotIndex }

            func tallyMask(_ masks: [UInt8]) -> [Int] { var c = [Int](repeating: 0, count: 5); for m in masks where m != 0 { for i in 0..<5 where (m & (UInt8(1) << i)) != 0 { c[i] += 1 } }; return c }
            let surfSess = tallyMask(sessionSurfaceMasks), surfSub = tallyMask(subagentSurfaceMasks)
            var clientSurfaces: [UsageClientSurfaceSummary] = []; clientSurfaces.reserveCapacity(5)
            for slot in 0..<5 where surfaceBuckets[slot].requestCount > 0 {
                let acc = surfaceBuckets[slot], sh = shares(for: acc)
                clientSurfaces.append(UsageClientSurfaceSummary(surface: UsageAggregator.surfaceFromSlotIndex(UInt8(slot)), requestCount: acc.requestCount, totalTokens: acc.totalTokens, inputTokens: acc.inputTokens, outputTokens: acc.outputTokens, thinkingTokens: acc.thinkingTokens, cacheReadTokens: acc.cacheReadTokens, cacheWriteTokens: acc.cacheWriteTokens, estimatedCostUSD: sh.costDec, cacheNetSavingsUSD: acc.cacheNetSavingsUSD.toDecimal(), costShare: sh.costShare, tokenShare: sh.tokenShare, thinkingShareOfOutput: sh.thinkingShare, longContextRequestCount: acc.longContextRequestCount, hasPricedTurns: acc.pricedRequestCount > 0, sessionCount: surfSess[slot], subagentCount: surfSub[slot], thinkingReportedRequestCount: acc.thinkingReportedRequestCount, pricedRequestCount: acc.pricedRequestCount, unpricedRequestCount: acc.unpricedRequestCount))
            }
            clientSurfaces.sort {
                let lu = $0.surface == .unknown, ru = $1.surface == .unknown; if lu != ru { return !lu }
                if $0.estimatedCostUSD != $1.estimatedCostUSD { return $0.estimatedCostUSD > $1.estimatedCostUSD }
                if $0.totalTokens != $1.totalTokens { return $0.totalTokens > $1.totalTokens }
                return $0.surface.rawValue < $1.surface.rawValue
            }

            let rhythm = precomputedHistoricalRhythm ?? {
                let b: WindowBoundsInfo = (windowEndExclusive != nil && cutoffDate != nil)
                    ? WindowBoundsInfo.from(interval: DateInterval(start: cutoffDate!, end: max(cutoffDate!.addingTimeInterval(1), windowEndExclusive!)), calendar: catalogs.calendar)
                    : WindowBoundsInfo.from(cutoffDate: cutoffDate, now: now, calendar: catalogs.calendar)
                return UsageAggregator.buildHistoricalRhythm(matrixCells: catalogs.allHistoryMatrixCells, days: catalogs.allHistoryDays, timestampedTurnCount: catalogs.allHistoryTimestampedTurnCount, windowBounds: b, basePairs: catalogs.baseWeekdayHourPairs, referenceNow: now, calendar: catalogs.calendar)
            }()
            let (burnState, burnDetail) = (precomputedBurnRate != nil && precomputedBurnRateDetail != nil) ? (precomputedBurnRate!, precomputedBurnRateDetail!) : UsageAggregator.computeRolling5hBurnRateWithDetail(now: now, epochHours: catalogs.epochHours)

            return UsageAggregateSnapshot(
                timeRange: timeRange, generatedAt: now, totalRequests: s.totalRequests, pricedRequests: s.pricedRequests, unpricedRequests: s.unpricedRequests,
                totalInputTokens: s.totalInputTokens, totalOutputTokens: s.totalOutputTokens, totalThinkingTokens: s.totalThinkingTokens,
                totalCacheReadTokens: s.totalCacheReadTokens, totalCacheWrite5mTokens: s.totalCacheWrite5mTokens, totalCacheWrite1hTokens: s.totalCacheWrite1hTokens,
                overallCacheHitRate: ovEligPrompt > 0 ? Double(ovEligRead) / Double(ovEligPrompt) : nil,
                weightedDecodeTokensPerSecond: s.overallDecodeStreamingMsSum > 0 ? Double(s.overallDecodeOutputSum) / (Double(s.overallDecodeStreamingMsSum) / 1_000.0) : nil,
                weightedE2ETokensPerSecond: ovE2ETPS, weightedEstimatedTokensPerSecond: ovE2ETPS, medianTTFTMs: UsageAggregator.exactMedian(of: overallTTFTSamples),
                totalCostUSD: totalCostUSD, models: sortedModels, dailyBuckets: dailyBuckets, hourlyBuckets: hourlyBuckets, requests: requests,
                finOps: finOps, costAnatomy: costAnatomy, sessionTrees: finSess, workspaces: finWs,
                sessionScatterPoints: UsageAggregator.buildSessionScatterPoints(from: finSess), effortTiers: effortTiers, clientSurfaces: clientSurfaces,
                activityMatrix: UsageAggregator.buildActivityMatrix(matrixCells: matrixCells, timestampedTurnCount: s.timestampedTurnCount, cutoffDate: cutoffDate, now: now, calendar: catalogs.calendar),
                calendarHeatmap: UsageAggregator.buildCalendarHeatmap(days: days, dayCatalog: catalogs.days, cutoffDate: cutoffDate, referenceNow: now, calendar: catalogs.calendar, previousHeatmap: previousCalendarHeatmap),
                historicalRhythm: rhythm, rolling5hBurnRate: burnState, rolling5hBurnRateDetail: burnDetail, metadataAvailability: catalogs.metadataAvailability
            )
        }
    }

    public static func filterSessionTrees(_ sessions: [UsageSessionTreeSummary], focusedBucketInterval interval: DateInterval?) -> [UsageSessionTreeSummary] {
        guard let interval else { return sessions }
        return sessions.filter { $0.stepTrajectory.contains { s in s.timestamp.map { $0 >= interval.start && $0 < interval.end } ?? false } }
    }

    public static func filterSessionScatterPoints(_ points: [UsageScatterPoint], sessions: [UsageSessionTreeSummary], focusedBucketInterval interval: DateInterval?) -> [UsageScatterPoint] {
        guard let interval else { return points }
        var ids: Set<String> = []; ids.reserveCapacity(sessions.count)
        for s in sessions where s.stepTrajectory.contains(where: { st in st.timestamp.map { $0 >= interval.start && $0 < interval.end } ?? false }) { ids.insert(s.rootConversationID) }
        return points.filter { ids.contains($0.conversationID) }
    }

    internal struct RequestSearchMatcher {
        let normalizedQuery: String; let needleUTF8: [UInt8]; let needleIsASCII: Bool
        let conversationMetadata: [String: UsageConversationMetadata]
        private var convCache: [String: Bool] = [:], modelCache: [ModelSearchTuple: Bool] = [:]

        init(query: String, conversationMetadata: [String: UsageConversationMetadata]) {
            normalizedQuery = query; let bytes = Array(query.utf8); needleUTF8 = bytes; needleIsASCII = bytes.allSatisfy { $0 < 0x80 }
            self.conversationMetadata = conversationMetadata; convCache.reserveCapacity(min(conversationMetadata.count + 16, 1_024)); modelCache.reserveCapacity(64)
        }

        @inline(__always) static func containsQueryUTF8(_ haystack: String, normalizedQuery: String, needleUTF8: [UInt8], needleIsASCII: Bool) -> Bool {
            if !needleIsASCII { return haystack.lowercased().contains(normalizedQuery) }
            let m = needleUTF8.count; guard m > 0 else { return true }; guard haystack.utf8.count >= m else { return false }
            let fastResult = haystack.utf8.withContiguousStorageIfAvailable { buf -> Int8 in
                let n = buf.count; for i in 0..<n where buf[i] >= 0x80 { return -1 }; guard n >= m else { return 0 }
                let firstNeedle = needleUTF8[0]
                for i in 0...(n - m) {
                    let b0 = buf[i]; guard ((b0 >= 65 && b0 <= 90) ? b0 &+ 32 : b0) == firstNeedle else { continue }
                    var matched = true, j = 1
                    while j < m { let bj = buf[i + j]; if ((bj >= 65 && bj <= 90) ? bj &+ 32 : bj) != needleUTF8[j] { matched = false; break }; j += 1 }
                    if matched { return 1 }
                }
                return 0
            }
            if let fastResult, fastResult >= 0 { return fastResult == 1 }
            return haystack.lowercased().contains(normalizedQuery)
        }

        @inline(__always) func containsQuery(_ haystack: String) -> Bool { Self.containsQueryUTF8(haystack, normalizedQuery: normalizedQuery, needleUTF8: needleUTF8, needleIsASCII: needleIsASCII) }

        mutating func matchesModel(_ r: UsageRequestRecord) -> Bool {
            let key = ModelSearchTuple(fam: r.canonicalFamilyID, raw: r.rawModelID, dispOpt: r.displayModelID, name: r.displayName)
            if let hit = modelCache[key] { return hit }
            let hit = containsQuery(r.displayName) || containsQuery(r.effectiveDisplayModelID) || containsQuery(r.rawModelID) || containsQuery(r.canonicalFamilyID)
            modelCache[key] = hit; return hit
        }

        mutating func matchesConversation(_ convID: String) -> Bool {
            if let hit = convCache[convID] { return hit }
            let meta = conversationMetadata[convID]
            var hit = containsQuery(convID) || (meta?.title.map { containsQuery($0) } ?? false) || (meta?.workspaceURI.map { containsQuery($0) } ?? false)
            if !hit, var parentID = meta?.parentConversationID {
                var visited: Set<String> = [convID], depth = 0
                while depth < UsageAggregator.maxParentTraversalDepth, visited.insert(parentID).inserted {
                    let pm = conversationMetadata[parentID]
                    if containsQuery(parentID) || (pm?.title.map { containsQuery($0) } ?? false) || (pm?.workspaceURI.map { containsQuery($0) } ?? false) { hit = true; break }
                    guard let np = pm?.parentConversationID else { break }; parentID = np; depth += 1
                }
            }
            convCache[convID] = hit; return hit
        }

        @inline(__always) mutating func matches(_ r: UsageRequestRecord) -> Bool {
            matchesModel(r) || matchesConversation(r.turnKey.conversationID) || (r.responseID.map { containsQuery($0) } ?? false)
        }
    }

    public static func filterAndSortRequests(
        _ requests: [UsageRequestRecord], modelFamilyID: String? = nil, timingFilter: UsageRequestTimingFilter = .all,
        sortKey: UsageRequestSortKey = .timeDescending, assumePreSortedByTimeDescending: Bool = true,
        focusedBucketInterval: DateInterval? = nil, heatmapDrillFilter: UsageHeatmapDrillFilter? = nil,
        diagnosticFilter: UsageRequestDiagnosticFilter = .all, requestAttributionFilter: UsageRequestAttributionFilter? = nil,
        searchQuery: String? = nil, conversationMetadata: [String: UsageConversationMetadata] = [:], calendar: Calendar = .current
    ) -> [UsageRequestRecord] {
        guard !requests.isEmpty else { return [] }
        let trimmedQ = searchQuery?.trimmingCharacters(in: .whitespacesAndNewlines), normQ = (trimmedQ?.isEmpty == false) ? trimmedQ!.lowercased() : nil
        let hasFilter = modelFamilyID != nil || timingFilter != .all || focusedBucketInterval != nil || heatmapDrillFilter != nil || diagnosticFilter != .all || requestAttributionFilter != nil || normQ != nil
        if sortKey == .timeDescending && assumePreSortedByTimeDescending && !hasFilter { return requests }
        return sortFilteredRequests(requests, modelFamilyID: modelFamilyID, timingFilter: timingFilter, focusedBucketInterval: focusedBucketInterval, heatmapDrillFilter: heatmapDrillFilter, diagnosticFilter: diagnosticFilter, requestAttributionFilter: requestAttributionFilter, normalizedQuery: normQ, conversationMetadata: conversationMetadata, calendar: calendar, directTimeOrder: sortKey == .timeDescending && assumePreSortedByTimeDescending, by: sortKey)
    }

    public static func sortRequests(_ requests: [UsageRequestRecord], by sortKey: UsageRequestSortKey) -> [UsageRequestRecord] {
        requests.count > 1 ? sortFilteredRequests(requests, modelFamilyID: nil, timingFilter: .all, by: sortKey) : requests
    }

    private struct RequestMetricSortKey {
        let primaryInt, secondaryInt: Int64; let primaryDouble, timestamp: Double; let index: Int; let tierRank: UInt8; let hasPrimary, hasTimestamp: Bool; let rareExactCost: Decimal?
    }

    private static func sortFilteredRequests(
        _ requests: [UsageRequestRecord], modelFamilyID: String?, timingFilter: UsageRequestTimingFilter,
        focusedBucketInterval: DateInterval? = nil, heatmapDrillFilter: UsageHeatmapDrillFilter? = nil,
        diagnosticFilter: UsageRequestDiagnosticFilter = .all, requestAttributionFilter: UsageRequestAttributionFilter? = nil,
        normalizedQuery: String? = nil, conversationMetadata: [String: UsageConversationMetadata] = [:],
        calendar: Calendar = .current, directTimeOrder: Bool = false, by sortKey: UsageRequestSortKey
    ) -> [UsageRequestRecord] {
        let cap = modelFamilyID == nil ? requests.count : min(requests.count, 1_024)
        var dayKeyCache = heatmapDrillFilter != nil ? DayKeyCache(calendar: calendar) : nil
        var searchMatcher = normalizedQuery.map { RequestSearchMatcher(query: $0, conversationMetadata: conversationMetadata) }
        var directOut: [UsageRequestRecord] = [], keys: [RequestMetricSortKey] = []
        if directTimeOrder { directOut.reserveCapacity(cap) } else { keys.reserveCapacity(cap) }

        for idx in requests.indices {
            let r = requests[idx]
            if let modelFamilyID, r.canonicalFamilyID != modelFamilyID { continue }
            if timingFilter == .timedOnly && r.primaryTokensPerSecond == nil { continue }
            if let fb = focusedBucketInterval { guard let ts = r.timestamp, ts >= fb.start, ts < fb.end else { continue } }
            if let hd = heatmapDrillFilter {
                guard let ts = r.timestamp else { continue }; let info = dayKeyCache!.dayAndHourInfo(for: ts)
                switch hd { case .calendarDay(let dk): if info.dayKey != dk { continue }; case .weekdayHourPair(let wd, let hs): if Int(info.weekdayMon0) != wd || info.hourOfDay < hs || info.hourOfDay >= hs + 2 { continue } }
            }
            switch diagnosticFilter {
            case .all: break; case .longContext: if !r.costBreakdown.usedAboveThresholdRates && !UsageDiagnosticThresholds.isLongContext(totalPromptTokens: r.totalPromptTokens) { continue }
            case .lowCache: if !UsageDiagnosticThresholds.isLowCache(cacheHitRate: r.cacheHitRate) { continue }
            case .highThinking: if !UsageDiagnosticThresholds.isHighThinking(thinkingTokens: r.thinkingTokens, outputTokens: r.outputTokens) { continue }
            case .unpriced: if r.isPriced { continue }
            }
            if let raf = requestAttributionFilter {
                switch raf {
                case .modelFamily(let fid): if r.canonicalFamilyID != fid { continue }
                case .effortTier(let t): if r.effortTier != t { continue }
                case .clientSurface(let s):
                    let eff = (r.clientSurface != nil && r.clientSurface != .unknown) ? r.clientSurface! : (conversationMetadata[r.turnKey.conversationID]?.clientSurface ?? .unknown)
                    if eff != s { continue }
                }
            }
            if searchMatcher != nil, !searchMatcher!.matches(r) { continue }
            if directTimeOrder { directOut.append(r); continue }

            let ts = r.timestamp, tsRef = ts?.timeIntervalSinceReferenceDate ?? 0, hasTS = ts != nil
            switch sortKey {
            case .timeDescending: keys.append(RequestMetricSortKey(primaryInt: 0, secondaryInt: 0, primaryDouble: 0, timestamp: tsRef, index: idx, tierRank: 0, hasPrimary: false, hasTimestamp: hasTS, rareExactCost: nil))
            case .decodeSpeedDescending, .estimatedSpeedDescending, .cacheHitRateDescending:
                let metric: Double?, rank: UInt8
                if sortKey == .decodeSpeedDescending { metric = r.decodeTokensPerSecond; rank = metric != nil ? 2 : 0 }
                else if sortKey == .estimatedSpeedDescending { metric = r.primaryTokensPerSecond; switch r.speedMeasurementKind { case .exactDecode: rank = 2; case .bufferedE2E: rank = 1; case .unmeasured: rank = 0 } }
                else { metric = r.cacheHitRate; rank = metric != nil ? 2 : 0 }
                keys.append(RequestMetricSortKey(primaryInt: 0, secondaryInt: 0, primaryDouble: metric ?? 0, timestamp: tsRef, index: idx, tierRank: rank, hasPrimary: metric != nil, hasTimestamp: hasTS, rareExactCost: nil))
            case .ttftAscending, .durationDescending:
                let m = (sortKey == .ttftAscending) ? r.ttftMs : r.totalDurationMs
                keys.append(RequestMetricSortKey(primaryInt: m ?? 0, secondaryInt: 0, primaryDouble: 0, timestamp: tsRef, index: idx, tierRank: m != nil ? 2 : 0, hasPrimary: m != nil, hasTimestamp: hasTS, rareExactCost: nil))
            case .tokensDescending:
                keys.append(RequestMetricSortKey(primaryInt: r.totalTokens, secondaryInt: 0, primaryDouble: 0, timestamp: tsRef, index: idx, tierRank: 0, hasPrimary: true, hasTimestamp: hasTS, rareExactCost: nil))
            case .costDescending:
                let c = r.totalCostUSD, fp = c.flatMap(exactPicodollars(from:))
                keys.append(RequestMetricSortKey(primaryInt: fp ?? 0, secondaryInt: r.totalTokens, primaryDouble: 0, timestamp: tsRef, index: idx, tierRank: 0, hasPrimary: c != nil, hasTimestamp: hasTS, rareExactCost: (c != nil && fp == nil) ? c : nil))
            }
        }
        if directTimeOrder { return directOut }
        keys.sort { lhs, rhs in
            switch sortKey {
            case .timeDescending: break
            case .decodeSpeedDescending, .estimatedSpeedDescending, .cacheHitRateDescending:
                if lhs.tierRank != rhs.tierRank { return lhs.tierRank > rhs.tierRank }
                if lhs.hasPrimary != rhs.hasPrimary { return lhs.hasPrimary }
                if lhs.hasPrimary && lhs.primaryDouble != rhs.primaryDouble { return lhs.primaryDouble > rhs.primaryDouble }
            case .ttftAscending, .durationDescending:
                if lhs.hasPrimary != rhs.hasPrimary { return lhs.hasPrimary }
                if lhs.hasPrimary && lhs.primaryInt != rhs.primaryInt { return sortKey == .ttftAscending ? (lhs.primaryInt < rhs.primaryInt) : (lhs.primaryInt > rhs.primaryInt) }
            case .tokensDescending:
                if lhs.primaryInt != rhs.primaryInt { return lhs.primaryInt > rhs.primaryInt }
            case .costDescending:
                if lhs.hasPrimary != rhs.hasPrimary { return lhs.hasPrimary }
                if lhs.hasPrimary {
                    if lhs.rareExactCost == nil && rhs.rareExactCost == nil { if lhs.primaryInt != rhs.primaryInt { return lhs.primaryInt > rhs.primaryInt } }
                    else { var lc = lhs.rareExactCost ?? decimalFromPico(lhs.primaryInt), rc = rhs.rareExactCost ?? decimalFromPico(rhs.primaryInt); let cmp = NSDecimalCompare(&lc, &rc); if cmp != .orderedSame { return cmp == .orderedDescending } }
                }
                if lhs.secondaryInt != rhs.secondaryInt { return lhs.secondaryInt > rhs.secondaryInt }
            }
            if lhs.hasTimestamp != rhs.hasTimestamp { return lhs.hasTimestamp }
            if lhs.hasTimestamp && lhs.timestamp != rhs.timestamp { return lhs.timestamp > rhs.timestamp }
            return requests[lhs.index].turnKey > requests[rhs.index].turnKey
        }
        var res: [UsageRequestRecord] = []; res.reserveCapacity(keys.count); for k in keys { res.append(requests[k.index]) }; return res
    }

    public static func sortModels(_ models: [ModelUsageSummary], by sortKey: UsageModelSortKey) -> [ModelUsageSummary] {
        models.sorted { lhs, rhs in
            switch sortKey {
            case .costDescending:
                if let c = compareOptionalDescending(lhs.totalCostUSD, rhs.totalCostUSD) { return c }
                if lhs.totalTokens != rhs.totalTokens { return lhs.totalTokens > rhs.totalTokens }
            case .tokensDescending: if lhs.totalTokens != rhs.totalTokens { return lhs.totalTokens > rhs.totalTokens }
            case .requestsDescending: if lhs.requestCount != rhs.requestCount { return lhs.requestCount > rhs.requestCount }
            case .decodeSpeedDescending: if let c = compareOptionalDescending(lhs.decodeTokensPerSecond, rhs.decodeTokensPerSecond) { return c }
            case .estimatedSpeedDescending:
                let lr: UInt8 = lhs.decodeTokensPerSecond != nil ? 2 : (lhs.e2eTokensPerSecond != nil ? 1 : 0)
                let rr: UInt8 = rhs.decodeTokensPerSecond != nil ? 2 : (rhs.e2eTokensPerSecond != nil ? 1 : 0)
                if lr != rr { return lr > rr }
                if let c = compareOptionalDescending(lhs.primaryTokensPerSecond, rhs.primaryTokensPerSecond) { return c }
            case .ttftAscending: if let c = compareOptionalAscending(lhs.medianTTFTMs, rhs.medianTTFTMs) { return c }
            case .cacheHitRateDescending: if let c = compareOptionalDescending(lhs.cacheHitRate, rhs.cacheHitRate) { return c }
            case .nameAscending: let nc = lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName); if nc != .orderedSame { return nc == .orderedAscending }
            }
            return lhs.canonicalFamilyID < rhs.canonicalFamilyID
        }
    }

    private static func exactMedianImpl<T: Comparable>(_ work: inout [T], toDouble: (T) -> Double) -> Double? {
        let count = work.count; guard count > 0 else { return nil }
        if count == 1 { return toDouble(work[0]) }
        if count == 2 { return (toDouble(work[0]) + toDouble(work[1])) / 2.0 }
        if count <= 32 { work.sort(); return count % 2 == 1 ? toDouble(work[count / 2]) : (toDouble(work[(count / 2) - 1]) + toDouble(work[count / 2])) / 2.0 }
        let upperIdx = count / 2; quickselect3Way(&work, targetIndex: upperIdx)
        let upper = work[upperIdx]; if count % 2 == 1 { return toDouble(upper) }
        var lower = work[0]; for i in 1..<upperIdx { let v = work[i]; if v > lower { lower = v } }
        return (toDouble(lower) + toDouble(upper)) / 2.0
    }
    public static func exactMedian(of samples: [Int64]) -> Double? { var w = samples; return exactMedianImpl(&w) { Double($0) } }
    public static func exactMedian(ofDoubles samples: [Double]) -> Double? { var w = samples; return exactMedianImpl(&w) { $0 } }
    private static func exactMedianInPlace(_ work: inout [Double]) -> Double? { exactMedianImpl(&work) { $0 } }

    private static func quickselect3Way<T: Comparable>(_ values: inout [T], targetIndex: Int) {
        var lo = 0, hi = values.count - 1, depthLimit = max(32, (Int.bitWidth - values.count.leadingZeroBitCount) * 3)
        while hi - lo > 16 {
            if depthLimit == 0 { values[lo...hi].sort(); return }; depthLimit -= 1
            let mid = lo + (hi - lo) / 2, a = values[lo], b = values[mid], c = values[hi]
            let pivot: T = ((a <= b && b <= c) || (c <= b && b <= a)) ? b : (((b <= a && a <= c) || (c <= a && a <= b)) ? a : c)
            var lt = lo, i = lo, gt = hi
            while i <= gt {
                let v = values[i]
                if v < pivot { if i != lt { values.swapAt(lt, i) }; lt += 1; i += 1 }
                else if v > pivot { values.swapAt(i, gt); gt -= 1 } else { i += 1 }
            }
            if targetIndex < lt { hi = lt - 1 } else if targetIndex > gt { lo = gt + 1 } else { return }
        }
        if lo < hi { for i in (lo + 1)...hi { let key = values[i]; var j = i - 1; while j >= lo && values[j] > key { values[j + 1] = values[j]; j -= 1 }; values[j + 1] = key } }
    }

    private static func shouldPrefer(_ candidate: RawUsageTurn, over existing: RawUsageTurn) -> Bool {
        if candidate.source != existing.source { return candidate.source == .sqliteProtobuf }
        if candidate.hasNativeTiming != existing.hasNativeTiming { return candidate.hasNativeTiming }
        switch (candidate.timestamp, existing.timestamp) {
        case (.some, .none): return true; case (.none, .some): return false; case (.some(let l), .some(let r)) where l != r: return l > r; default: break
        }
        if candidate.totalTokens != existing.totalTokens { return candidate.totalTokens > existing.totalTokens }
        if candidate.inputTokens != existing.inputTokens { return candidate.inputTokens > existing.inputTokens }
        if candidate.rawModelID != existing.rawModelID { return candidate.rawModelID > existing.rawModelID }
        return (candidate.clientSurface != nil && candidate.clientSurface != .unknown) && !(existing.clientSurface != nil && existing.clientSurface != .unknown)
    }

    public static func normalizeWorkspaceURI(_ rawURI: String?) -> (canonicalPath: String, displayName: String, isTemporaryWorktree: Bool)? {
        guard let trimmed = rawURI?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        var path: String
        if trimmed.lowercased().hasPrefix("file://") {
            if let url = URL(string: trimmed), url.isFileURL, !url.path.isEmpty { path = url.path }
            else {
                var stripped = String(trimmed.dropFirst(7)); if stripped.lowercased().hasPrefix("localhost/") { stripped = String(stripped.dropFirst(9)) }
                path = stripped.removingPercentEncoding ?? stripped
            }
        } else { path = trimmed }
        while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
        guard !path.isEmpty, path != "/" else { return nil }
        let lowered = path.lowercased()
        let isTemp = ["antigravity", "antigravity-cli", "antigravity-ide", "antigravity-acp"].contains { lowered.contains("/.gemini/\($0)/worktrees/") || lowered.hasSuffix("/.gemini/\($0)/worktrees") }
        let display = URL(fileURLWithPath: path).lastPathComponent
        guard !display.isEmpty, display != "/" else { return nil }; return (path, display, isTemp)
    }

    public static func resolveRootConversationID(for conversationID: String, metadata: [String: UsageConversationMetadata], maxDepth: Int = maxParentTraversalDepth) -> (rootConversationID: String, effectiveDepth: Int) {
        let cap = max(1, maxDepth); var path = [conversationID], visited = [conversationID: 0], current = conversationID, hops = 0
        while hops < cap {
            guard let rp = metadata[current]?.parentConversationID?.trimmingCharacters(in: .whitespacesAndNewlines), !rp.isEmpty else { break }
            if let cs = visited[rp] { let root = path[cs...].min() ?? rp; return (root, conversationID == root ? 0 : max(1, metadata[conversationID]?.nestingDepth ?? hops)) }
            visited[rp] = path.count; path.append(rp); current = rp; hops += 1
        }
        return (current, current == conversationID ? 0 : max(hops, metadata[conversationID]?.nestingDepth ?? 0))
    }

    /// Generates Usage × Cost scatter points at `.session` granularity with deterministic outlier tagging.
    /// Excludes completely unpriced sessions (`pricedRequestCount == 0`, C8).
    private struct ScatterDraft {
        let id, label, primaryModelFamilyID, primaryModelName, conversationID: String; let subtitle: String?; let granularity: UsageScatterGranularity
        let requestCount: Int; let totalTokens, outputTokens, totalPromptTokens: Int64; let totalCostUSD: Double
        let blendedUSDPerMillionTokens, cacheHitRate: Double?; let usedAboveThreshold: Bool; let timestamp: Date?; let stepIndex: Int?
    }

    public static func buildSessionScatterPoints(from sessions: [UsageSessionTreeSummary]) -> [UsageScatterPoint] {
        guard !sessions.isEmpty else { return [] }
        let drafts: [ScatterDraft] = sessions.compactMap { s in
            guard s.pricedRequestCount > 0, s.totalTokens > 0 else { return nil }
            let costD = decimalToDouble(s.totalCostUSD), sub = s.subagentCount > 0 ? "\(s.workspaceName) · \(s.primaryModelName) · \(s.subagentCount) subagents" : "\(s.workspaceName) · \(s.primaryModelName)"
            return ScatterDraft(id: "session:\(s.rootConversationID)", label: s.title, primaryModelFamilyID: s.primaryModelFamilyID, primaryModelName: s.primaryModelName, conversationID: s.rootConversationID, subtitle: sub, granularity: .session, requestCount: max(1, s.requestCount), totalTokens: s.totalTokens, outputTokens: s.totalOutputTokens, totalPromptTokens: s.totalPromptTokens, totalCostUSD: costD, blendedUSDPerMillionTokens: costD / (Double(s.totalTokens) / 1_000_000.0), cacheHitRate: s.cacheHitRate, usedAboveThreshold: s.longContextRequestCount > 0, timestamp: s.lastActivityAt ?? s.startedAt, stepIndex: s.firstLongContextStepIndex)
        }
        return classifyScatterOutliers(drafts)
    }

    public static func buildRequestScatterPoints(from requests: [UsageRequestRecord], sessionTrees: [UsageSessionTreeSummary] = [], metadataByConversationID: [String: UsageConversationMetadata] = [:], limit: Int? = nil) -> [UsageScatterPoint] {
        guard !requests.isEmpty else { return [] }
        var ctxByConv: [String: (title: String, ws: String, agent: String?)] = [:]; ctxByConv.reserveCapacity(sessionTrees.count * 2)
        for tree in sessionTrees { ctxByConv[tree.rootConversationID] = (tree.title, tree.workspaceName, nil); for sub in tree.subagents { ctxByConv[sub.conversationID] = (tree.title, tree.workspaceName, sub.agentName) } }
        var drafts: [ScatterDraft] = []; drafts.reserveCapacity(requests.count)
        for rec in requests {
            guard rec.isPriced, rec.totalTokens > 0, let costUSD = rec.totalCostUSD else { continue }
            let costD = decimalToDouble(costUSD), convID = rec.turnKey.conversationID, label: String, subtitle: String
            if let ctx = ctxByConv[convID] {
                label = ctx.agent.map { "\($0) · \(rec.displayName)" } ?? "\(rec.displayName) · Step #\(rec.turnKey.stepIndex)"
                subtitle = ctx.agent != nil ? "\(ctx.ws) · \(ctx.title) · Step #\(rec.turnKey.stepIndex)" : "\(ctx.ws) · \(ctx.title)"
            } else if let meta = metadataByConversationID[convID] {
                let title = meta.title ?? fallbackSessionTitle(for: convID), wsName = normalizeWorkspaceURI(meta.workspaceURI).flatMap { $0.isTemporaryWorktree ? nil : $0.displayName } ?? unassignedWorkspaceDisplayName
                label = "\(rec.displayName) · Step #\(rec.turnKey.stepIndex)"; subtitle = "\(wsName) · \(title)"
            } else { label = "\(rec.displayName) · Step #\(rec.turnKey.stepIndex)"; subtitle = "Step #\(rec.turnKey.stepIndex)" }
            drafts.append(ScatterDraft(id: "req:\(convID)#\(rec.turnKey.stepIndex)", label: label, primaryModelFamilyID: rec.canonicalFamilyID, primaryModelName: rec.displayName, conversationID: convID, subtitle: subtitle, granularity: .request, requestCount: 1, totalTokens: rec.totalTokens, outputTokens: rec.outputTokens, totalPromptTokens: rec.totalPromptTokens, totalCostUSD: costD, blendedUSDPerMillionTokens: costD / (Double(rec.totalTokens) / 1_000_000.0), cacheHitRate: rec.cacheHitRate, usedAboveThreshold: rec.costBreakdown.usedAboveThresholdRates, timestamp: rec.timestamp, stepIndex: rec.turnKey.stepIndex))
        }
        let classified = classifyScatterOutliers(drafts); return (limit ?? 0) > 0 && classified.count > limit! ? downsampleScatterPoints(classified, limit: limit!) : classified
    }

    public static func downsampleScatterPoints(_ points: [UsageScatterPoint], limit: Int) -> [UsageScatterPoint] {
        guard limit > 0, points.count > limit else { return points }
        let outliers = points.filter(\.isOutlier).sorted { $0.totalCostUSD != $1.totalCostUSD ? $0.totalCostUSD > $1.totalCostUSD : $0.id < $1.id }
        if outliers.count >= limit { return Array(outliers.prefix(limit)) }
        let normals = points.filter { !$0.isOutlier }, budget = limit - outliers.count; var result = outliers; result.reserveCapacity(limit)
        if normals.count <= budget { result.append(contentsOf: normals); return result }
        let step = Double(normals.count) / Double(budget); var picked: Set<Int> = []; picked.reserveCapacity(budget)
        for i in 0..<budget { let idx = min(normals.count - 1, Int((Double(i) * step).rounded(.down))); if picked.insert(idx).inserted { result.append(normals[idx]) } }
        if result.count < limit { for idx in normals.indices where !picked.contains(idx) { result.append(normals[idx]); if result.count == limit { break } } }
        return result
    }

    private static func classifyScatterOutliers(_ drafts: [ScatterDraft]) -> [UsageScatterPoint] {
        guard !drafts.isEmpty else { return [] }
        var posCosts: [Double] = [], posRates: [Double] = []; posCosts.reserveCapacity(drafts.count); posRates.reserveCapacity(drafts.count)
        for d in drafts where d.totalCostUSD > 0 && d.totalTokens > 0 { posCosts.append(d.totalCostUSD); if let rate = d.blendedUSDPerMillionTokens, rate > 0 { posRates.append(rate) } }
        posCosts.sort(); posRates.sort(); let hasPeers = posCosts.count >= 4 && posRates.count >= 4
        let cQ1 = percentile(posCosts, q: 0.25), cMed = percentile(posCosts, q: 0.50), cQ3 = percentile(posCosts, q: 0.75), costFence = max(0, cQ3 - cQ1) > 0 ? (cQ3 + 1.5 * max(0, cQ3 - cQ1)) : (cMed * 2.5)
        let rQ1 = percentile(posRates, q: 0.25), rMed = percentile(posRates, q: 0.50), rQ3 = percentile(posRates, q: 0.75), rateFence = max(0, rQ3 - rQ1) > 0 ? (rQ3 + 1.5 * max(0, rQ3 - rQ1)) : (rMed * 2.0)
        return drafts.map { d in
            var reason: UsageScatterOutlierReason? = nil
            if d.totalCostUSD > 0 && d.totalTokens > 0 {
                if d.usedAboveThreshold { if (d.cacheHitRate ?? 0) < 0.65 || (hasPeers && (d.totalCostUSD > costFence || (d.blendedUSDPerMillionTokens ?? 0) > rateFence)) { reason = .longContextSurcharge } }
                else if hasPeers {
                    if let blended = d.blendedUSDPerMillionTokens, blended > rateFence && blended > rMed * 1.35 { if (d.cacheHitRate ?? 1) < 0.35 { reason = .lowCacheEfficiency } else if blended > rMed * 1.5 { reason = .highBlendedRate } }
                    else if d.totalCostUSD > costFence && d.totalCostUSD > cMed * 2.0 { reason = .highAbsoluteCost }
                }
            }
            return UsageScatterPoint(id: d.id, granularity: d.granularity, label: d.label, subtitle: d.subtitle, primaryModelFamilyID: d.primaryModelFamilyID, primaryModelName: d.primaryModelName, requestCount: d.requestCount, totalTokens: d.totalTokens, outputTokens: d.outputTokens, totalPromptTokens: d.totalPromptTokens, totalCostUSD: d.totalCostUSD, blendedUSDPerMillionTokens: d.blendedUSDPerMillionTokens, cacheHitRate: d.cacheHitRate, usedAboveThreshold: d.usedAboveThreshold, isOutlier: reason != nil, outlierReason: reason, timestamp: d.timestamp, conversationID: d.conversationID, stepIndex: d.stepIndex)
        }
    }

    private static func percentile(_ sorted: [Double], q: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }; if sorted.count == 1 { return sorted[0] }
        let pos = min(max(q, 0.0), 1.0) * Double(sorted.count - 1), lo = Int(pos.rounded(.down)), hi = Int(pos.rounded(.up))
        return lo == hi ? sorted[lo] : sorted[lo] + (sorted[hi] - sorted[lo]) * (pos - Double(lo))
    }

    @inline(__always) internal static func isStepChronologicallyBefore(_ lhs: UsageSessionStepPoint, _ rhs: UsageSessionStepPoint) -> Bool {
        switch (lhs.timestamp, rhs.timestamp) {
        case (.some(let l), .some(let r)) where l != r: return l < r; case (.some, .none): return true; case (.none, .some): return false
        default: if lhs.isSubagent != rhs.isSubagent { return !lhs.isSubagent }; return lhs.conversationID != rhs.conversationID ? (lhs.conversationID < rhs.conversationID) : (lhs.stepIndex < rhs.stepIndex)
        }
    }

    @inline(__always) internal static func decimalToDouble(_ value: Decimal) -> Double {
        if value.isNaN || value.isZero { return 0.0 }; let length = Int(value._length); guard length > 0 else { return 0.0 }
        let m = value._mantissa; var acc = 0.0
        switch length {
        case 8: acc = acc * 65536.0 + Double(m.7); fallthrough; case 7: acc = acc * 65536.0 + Double(m.6); fallthrough
        case 6: acc = acc * 65536.0 + Double(m.5); fallthrough; case 5: acc = acc * 65536.0 + Double(m.4); fallthrough
        case 4: acc = acc * 65536.0 + Double(m.3); fallthrough; case 3: acc = acc * 65536.0 + Double(m.2); fallthrough
        case 2: acc = acc * 65536.0 + Double(m.1); fallthrough; case 1: acc = acc * 65536.0 + Double(m.0)
        default: return 0.0
        }
        let scaled = acc * pow(10.0, Double(value._exponent)); guard scaled.isFinite else { return 0.0 }; return value._isNegative != 0 ? -scaled : scaled
    }

    @inline(__always) private static func fallbackLabel(prefix: String, for conversationID: String) -> String {
        let trimmed = conversationID.trimmingCharacters(in: .whitespacesAndNewlines); guard !trimmed.isEmpty else { return prefix }
        return "\(prefix) \(trimmed.count > 12 ? String(trimmed.prefix(8)) : trimmed)"
    }
    internal static func fallbackSessionTitle(for conversationID: String) -> String { fallbackLabel(prefix: "Session", for: conversationID) }
    internal static func fallbackSubagentName(for conversationID: String) -> String { fallbackLabel(prefix: "Subagent", for: conversationID) }

    internal struct ConversationTreeResolver: Sendable {
        struct ResolvedConversation: Sendable { let rootConversationID: String; let effectiveDepth: Int; let subagentName: String? }
        struct StaticRootInfo: Sendable { let title, workspaceID, workspaceDisplayName: String; let workspaceCanonicalPath: String?; let isUnassigned: Bool; let metaClientSurface: UsageClientSurface }
        private struct CanonicalWorkspace: Sendable { let workspaceID, displayName, canonicalPath: String }
        typealias SurfaceVotes = (antigravity: Int32, cli: Int32, ide: Int32, acp: Int32)

        let hasConversationMetadata: Bool
        private let metadataByID: [String: UsageConversationMetadata]
        private let resolvedByConvID: [String: ResolvedConversation]
        private let canonicalWorkspaceByRootID: [String: CanonicalWorkspace]

        init(metadata: [String: UsageConversationMetadata]) {
            self.hasConversationMetadata = !metadata.isEmpty; self.metadataByID = metadata
            guard !metadata.isEmpty else { self.resolvedByConvID = [:]; self.canonicalWorkspaceByRootID = [:]; return }
            var resolved: [String: ResolvedConversation] = [:]; resolved.reserveCapacity(metadata.count)
            var candidates: [String: [(depth: Int, ws: CanonicalWorkspace)]] = [:]
            for (convID, meta) in metadata {
                let (rootID, depth) = UsageAggregator.resolveRootConversationID(for: convID, metadata: metadata, maxDepth: UsageAggregator.maxParentTraversalDepth)
                let agentName: String? = {
                    if let name = meta.agentName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty { return name }
                    if convID != rootID, let title = meta.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty { return title }
                    return nil
                }()
                resolved[convID] = ResolvedConversation(rootConversationID: rootID, effectiveDepth: depth, subagentName: agentName)
                if let norm = UsageAggregator.normalizeWorkspaceURI(meta.workspaceURI), !norm.isTemporaryWorktree {
                    candidates[rootID, default: []].append((depth: convID == rootID ? 0 : max(1, depth), ws: CanonicalWorkspace(workspaceID: norm.canonicalPath, displayName: norm.displayName, canonicalPath: norm.canonicalPath)))
                }
            }
            var canonicalByRoot: [String: CanonicalWorkspace] = [:]; canonicalByRoot.reserveCapacity(candidates.count)
            for (rootID, list) in candidates {
                if let best = list.min(by: { $0.depth != $1.depth ? $0.depth < $1.depth : $0.ws.canonicalPath < $1.ws.canonicalPath }) {
                    canonicalByRoot[rootID] = best.ws
                }
            }
            self.resolvedByConvID = resolved; self.canonicalWorkspaceByRootID = canonicalByRoot
        }

        func resolveConversation(_ conversationID: String) -> ResolvedConversation {
            resolvedByConvID[conversationID] ?? ResolvedConversation(rootConversationID: conversationID, effectiveDepth: 0, subagentName: nil)
        }

        func clientSurface(for conversationID: String, rootConversationID: String) -> UsageClientSurface {
            if let direct = metadataByID[conversationID]?.clientSurface, direct != .unknown { return direct }
            if rootConversationID != conversationID, let root = metadataByID[rootConversationID]?.clientSurface, root != .unknown { return root }
            return .unknown
        }

        func staticRootInfo(for rootConversationID: String) -> StaticRootInfo {
            let rootMeta = metadataByID[rootConversationID]
            let trimmedTitle = rootMeta?.title?.trimmingCharacters(in: .whitespacesAndNewlines)
            let title = (trimmedTitle?.isEmpty == false) ? trimmedTitle! : UsageAggregator.fallbackSessionTitle(for: rootConversationID)
            if let ws = canonicalWorkspaceByRootID[rootConversationID] {
                return StaticRootInfo(title: title, workspaceID: ws.workspaceID, workspaceDisplayName: ws.displayName, workspaceCanonicalPath: ws.canonicalPath, isUnassigned: false, metaClientSurface: rootMeta?.clientSurface ?? .unknown)
            }
            return StaticRootInfo(title: title, workspaceID: UsageAggregator.unassignedWorkspaceID, workspaceDisplayName: UsageAggregator.unassignedWorkspaceDisplayName, workspaceCanonicalPath: nil, isUnassigned: true, metaClientSurface: rootMeta?.clientSurface ?? .unknown)
        }

        static func resolveSurface(metaSurface: UsageClientSurface, rootVotes: SurfaceVotes, allVotes: SurfaceVotes) -> UsageClientSurface {
            if metaSurface != .unknown { return metaSurface }
            return dominantSurface(from: rootVotes) ?? dominantSurface(from: allVotes) ?? .unknown
        }

        private static func dominantSurface(from votes: SurfaceVotes) -> UsageClientSurface? {
            var best: UsageClientSurface? = nil, bestCount: Int32 = 0
            if votes.antigravity > bestCount { bestCount = votes.antigravity; best = .antigravity }
            if votes.acp > bestCount { bestCount = votes.acp; best = .antigravityACP }
            if votes.cli > bestCount { bestCount = votes.cli; best = .antigravityCLI }
            if votes.ide > bestCount { best = .antigravityIDE }
            return best
        }
    }

    private static func summarizeProvenance(pricedCount: Int, tierMask: UInt8) -> CostProvenance {
        guard pricedCount > 0, tierMask != 0 else { return .unpriced }
        if (tierMask & 1) != 0 { return .priced(.modelsDev) }
        if (tierMask & 2) != 0 { return .priced(.liteLLM) }
        if (tierMask & 4) != 0 { return .priced(.bundled) }
        return (tierMask & 8) != 0 ? .priced(.rateSchedule) : .unpriced
    }

    internal struct DayKeyCache: Sendable {
        struct DayAndHourInfo: Sendable { let dayKey, hourKey: String; let dayStart, hourStart: Date; let civilDayNumber: Int64; let weekdayMon0: UInt8; let hourOfDay: Int }
        struct DayHourSlots { let daySlot, hourSlot: Int32; let weekdayMon0, localHour: UInt8; let hourEpochIndex: Int64 }
        private struct DayInterval: Sendable {
            let start, end: Date; let startRef, endRef: Double; let dayKey: String; let civilDayNumber: Int64; let weekdayMon0: UInt8; let isStandard24HourDay: Bool
            let startEpochHour: Int64; let exactHourlyAligned: Bool
            var daySlot: Int32 = -1; var hourSlots = [Int32](repeating: -1, count: 24)
        }
        private let calendar: Calendar; private var intervals: [DayInterval] = []; private var lastIndex = -1
        init(calendar: Calendar) { self.calendar = calendar }

        @inline(__always) mutating func slots(for date: Date, tsRef: Double, dayTable: inout SlotTable<String, DaySlotInfo>, hourTable: inout SlotTable<String, HourSlotInfo>) -> DayHourSlots {
            let idx = dayIntervalIndex(for: date, tsRef: tsRef)
            if intervals[idx].daySlot < 0 { let k = intervals[idx].dayKey, st = intervals[idx].start, civ = intervals[idx].civilDayNumber; intervals[idx].daySlot = dayTable.intern(k) { DaySlotInfo(dayKey: k, dayStart: st, civilDayNumber: civ) } }
            let dSlot = intervals[idx].daySlot, wd = intervals[idx].weekdayMon0
            if intervals[idx].isStandard24HourDay {
                let h = min(max(Int((tsRef - intervals[idx].startRef) / 3_600.0), 0), 23); var hSlot = intervals[idx].hourSlots[h]
                if hSlot < 0 {
                    let hKey = UsageAggregator.formatISOHourKey(dayKey: intervals[idx].dayKey, hourOfDay: h), hStart = Date(timeIntervalSinceReferenceDate: intervals[idx].startRef + Double(h) * 3_600.0)
                    hSlot = hourTable.intern(hKey) { HourSlotInfo(hourKey: hKey, hourStart: hStart, hourOfDay: h) }; intervals[idx].hourSlots[h] = hSlot
                }
                let ep = intervals[idx].exactHourlyAligned ? (intervals[idx].startEpochHour + Int64(h)) : UsageAggregator.epochHourIndex(for: date)
                return DayHourSlots(daySlot: dSlot, hourSlot: hSlot, weekdayMon0: wd, localHour: UInt8(h), hourEpochIndex: ep)
            }
            let (hourOfDay, hourStart) = nonStandardHourInfo(for: date, intervalStart: intervals[idx].start), hKey = UsageAggregator.formatISOHourKey(dayKey: intervals[idx].dayKey, hourOfDay: hourOfDay)
            let hSlot = hourTable.intern(hKey) { HourSlotInfo(hourKey: hKey, hourStart: hourStart, hourOfDay: hourOfDay) }
            return DayHourSlots(daySlot: dSlot, hourSlot: hSlot, weekdayMon0: wd, localHour: UInt8(min(max(hourOfDay, 0), 23)), hourEpochIndex: UsageAggregator.epochHourIndex(for: date))
        }

        mutating func dayAndHourInfo(for date: Date) -> DayAndHourInfo {
            let tsRef = date.timeIntervalSinceReferenceDate, interval = intervals[dayIntervalIndex(for: date, tsRef: tsRef)]
            let (hourOfDay, hourStart): (Int, Date) = !interval.isStandard24HourDay ? nonStandardHourInfo(for: date, intervalStart: interval.start) : {
                let h = min(max(Int((tsRef - interval.startRef) / 3_600.0), 0), 23); return (h, Date(timeIntervalSinceReferenceDate: interval.startRef + Double(h) * 3_600.0))
            }()
            return DayAndHourInfo(dayKey: interval.dayKey, hourKey: UsageAggregator.formatISOHourKey(dayKey: interval.dayKey, hourOfDay: hourOfDay), dayStart: interval.start, hourStart: hourStart, civilDayNumber: interval.civilDayNumber, weekdayMon0: interval.weekdayMon0, hourOfDay: hourOfDay)
        }

        private func nonStandardHourInfo(for date: Date, intervalStart: Date) -> (hourOfDay: Int, hourStart: Date) {
            if let hourInt = calendar.dateInterval(of: .hour, for: date) {
                var canonicalStart = hourInt.start; let resolvedHour = calendar.component(.hour, from: canonicalStart), oneEarlier = canonicalStart.addingTimeInterval(-3_600.0)
                if oneEarlier >= intervalStart, calendar.component(.hour, from: oneEarlier) == resolvedHour { canonicalStart = oneEarlier }
                return (resolvedHour, canonicalStart)
            }
            let clamped = min(max(Int(date.timeIntervalSince(intervalStart) / 3_600.0), 0), 23); return (clamped, intervalStart.addingTimeInterval(Double(clamped) * 3_600.0))
        }

        @inline(__always) private mutating func dayIntervalIndex(for date: Date, tsRef: Double) -> Int {
            if lastIndex >= 0 { let last = intervals[lastIndex]; if tsRef >= last.startRef && tsRef < last.endRef { return lastIndex } }
            var lo = 0, hi = intervals.count; while lo < hi { let m = lo + (hi - lo) / 2; if intervals[m].startRef <= tsRef { lo = m + 1 } else { hi = m } }
            let cand = lo - 1; if cand >= 0, tsRef >= intervals[cand].startRef && tsRef < intervals[cand].endRef { lastIndex = cand; return cand }
            let start: Date, end: Date
            if let d = calendar.dateInterval(of: .day, for: date), d.duration > 0 { start = d.start; end = d.end }
            else { start = calendar.startOfDay(for: date); end = calendar.date(byAdding: .day, value: 1, to: start) ?? start.addingTimeInterval(86_400) }
            let comps = calendar.dateComponents([.year, .month, .day], from: start), y = comps.year ?? 1970, m = comps.month ?? 1, d = comps.day ?? 1
            let civil = UsageAggregator.unixDaysFromCivilDate(year: y, month: m, day: d), sRef = start.timeIntervalSinceReferenceDate, eRef = end.timeIntervalSinceReferenceDate
            let sUnix = start.timeIntervalSince1970, isStd = abs(eRef - sRef - 86_400.0) < 0.5
            let exactH = isStd && abs(sUnix - floor(sUnix / 3_600.0) * 3_600.0) < 0.001
            intervals.insert(DayInterval(start: start, end: end, startRef: sRef, endRef: eRef, dayKey: UsageAggregator.formatISODate(year: y, month: m, day: d), civilDayNumber: civil, weekdayMon0: UInt8(UsageAggregator.weekdayMon0FromUnixDays(civil)), isStandard24HourDay: isStd, startEpochHour: UsageAggregator.epochHourIndex(for: start), exactHourlyAligned: exactH), at: lo)
            lastIndex = lo; return lo
        }
    }

    internal static func resolveDisplayModelID(rawModelID: String, displayLabel: String?, canonicalFamilyID: String) -> String {
        let baseTrimmed = rawModelID.trimmingCharacters(in: .whitespacesAndNewlines), baseLower = baseTrimmed.lowercased()
        let orchMapped: String? = switch baseLower {
        case "gemini-pro-orchestrator": "gemini-4-carbon"
        case "gemini-pro-orchestrator-argon", "gemini-pro-orchestrator-g1-pro": "gemini-4-argon"
        case "gemini-pro-orchestrator-neon": "gemini-4-neon"
        case "gemini-flash-worker-agy": "gemini-4-hydrogen"
        default: nil
        }
        if let label = displayLabel {
            let cand = modelIDOf(label), cLower = cand.lowercased()
            let genericOrch: Set<String> = ["orchestrator-carbon", "orchestrator-argon", "orchestrator-neon", "gemini-pro-orchestrator", "gemini-pro-orchestrator-argon", "gemini-pro-orchestrator-g1-pro", "gemini-pro-orchestrator-neon"]
            if !cand.isEmpty && cLower != "unknown" && !(orchMapped != nil && (genericOrch.contains(cLower) || cLower == "gemini-flash" || cLower == "gemini-flash-worker-agy")) {
                return cand
            }
        }
        if let orchMapped { return orchMapped }
        return (!baseTrimmed.isEmpty && baseLower != "unknown" && !baseLower.hasPrefix("model_placeholder_")) ? modelIDOf(baseTrimmed) : canonicalFamilyID
    }

    private static func modelIDOf(_ display: String) -> String {
        let t = display.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return "" }
        guard t.contains(" ") else { return t }
        return t.lowercased().replacingOccurrences(of: " (", with: "-").replacingOccurrences(of: "(", with: "").replacingOccurrences(of: ")", with: "")
            .split(whereSeparator: { $0.isWhitespace }).joined(separator: "-")
    }

    @inline(__always) private static func formatISODate(year: Int, month: Int, day: Int) -> String {
        guard year >= 0 && year <= 9999 && month >= 1 && month <= 12 && day >= 1 && day <= 31 else {
            return "\(year >= 1000 ? "\(year)" : String(format: "%04d", max(0, year)))-\(month >= 10 ? "\(month)" : "0\(max(0, month))")-\(day >= 10 ? "\(day)" : "0\(max(0, day))")"
        }
        return String(unsafeUninitializedCapacity: 10) { b in
            let z: UInt8 = 48
            b[0] = z &+ UInt8(year / 1000); b[1] = z &+ UInt8((year / 100) % 10); b[2] = z &+ UInt8((year / 10) % 10); b[3] = z &+ UInt8(year % 10)
            b[4] = 45; b[5] = z &+ UInt8(month / 10); b[6] = z &+ UInt8(month % 10); b[7] = 45; b[8] = z &+ UInt8(day / 10); b[9] = z &+ UInt8(day % 10)
            return 10
        }
    }

    @inline(__always) private static func formatISOHourKey(dayKey: String, hourOfDay: Int) -> String {
        guard dayKey.utf8.count == 10 && hourOfDay >= 0 && hourOfDay <= 23 else {
            return "\(dayKey)T\(hourOfDay >= 10 ? "\(hourOfDay)" : "0\(max(0, hourOfDay))")"
        }
        return String(unsafeUninitializedCapacity: 13) { b in
            var idx = 0; for byte in dayKey.utf8 { b[idx] = byte; idx += 1 }
            b[10] = 84; b[11] = 48 &+ UInt8(hourOfDay / 10); b[12] = 48 &+ UInt8(hourOfDay % 10)
            return 13
        }
    }

    private static func compareOptionalDescending<T: Comparable>(_ lhs: T?, _ rhs: T?) -> Bool? { compareOptional(lhs, rhs, descending: true) }
    private static func compareOptionalAscending<T: Comparable>(_ lhs: T?, _ rhs: T?) -> Bool? { compareOptional(lhs, rhs, descending: false) }
    private static func compareOptional<T: Comparable>(_ lhs: T?, _ rhs: T?, descending: Bool) -> Bool? {
        switch (lhs, rhs) { case (.some(let l), .some(let r)): return l == r ? nil : (descending ? l > r : l < r); case (.some, .none): return true; case (.none, .some): return false; default: return nil }
    }

    internal struct ModelLookupCacheKey: Hashable, Sendable { let rawModelID: String; let displayLabel: String? }

    internal struct SchedulePicoPair: Sendable { let base, above: EffectiveTierPicoRates? }

    internal final class CachedModelResolution: Sendable {
        let normalized: NormalizedModelID; let preparedPricing: PricingCatalog.PreparedModelPricing?; let defaultDisplayName, defaultRecordDisplayName, displayModelID: String
        let defaultResolvedDisplay, defaultMatchedProviderID, defaultProviderID: String?
        let supportsCaching, hasSchedules: Bool; let effortTier: UsageEffortTier
        let defaultBasePico, defaultAbovePico: EffectiveTierPicoRates?; let schedulePicos: [SchedulePicoPair]

        init(normalized: NormalizedModelID, preparedPricing: PricingCatalog.PreparedModelPricing?, defaultDisplayName: String, displayModelID: String, supportsCaching: Bool, effortTier: UsageEffortTier) {
            self.normalized = normalized; self.preparedPricing = preparedPricing; self.defaultDisplayName = defaultDisplayName
            self.displayModelID = displayModelID; self.supportsCaching = supportsCaching; self.effortTier = effortTier; self.defaultProviderID = normalized.preferredProviders.first
            if let pp = preparedPricing {
                let rd = pp.defaultOutcome.resolved.displayName
                self.defaultRecordDisplayName = rd ?? defaultDisplayName
                self.defaultResolvedDisplay = (rd?.isEmpty == false) ? rd : nil; self.defaultMatchedProviderID = pp.defaultOutcome.resolved.matchedProviderID
                self.hasSchedules = !pp.preparedSchedules.isEmpty
                self.defaultBasePico = EffectiveTierPicoRates(rates: pp.defaultOutcome.baseEffectiveRates)
                self.defaultAbovePico = pp.defaultOutcome.aboveEffectiveRates.flatMap(EffectiveTierPicoRates.init)
                self.schedulePicos = self.hasSchedules ? pp.preparedSchedules.map { SchedulePicoPair(base: EffectiveTierPicoRates(rates: $0.outcome.baseEffectiveRates), above: $0.outcome.aboveEffectiveRates.flatMap(EffectiveTierPicoRates.init)) } : []
            } else {
                self.defaultRecordDisplayName = defaultDisplayName; self.defaultResolvedDisplay = nil; self.defaultMatchedProviderID = nil
                self.hasSchedules = false; self.defaultBasePico = nil; self.defaultAbovePico = nil; self.schedulePicos = []
            }
        }

        @inline(__always) func scheduleIndex(for timestamp: Date?) -> Int {
            guard hasSchedules, let ts = timestamp, let pp = preparedPricing else { return -1 }
            for i in pp.preparedSchedules.indices where pp.preparedSchedules[i].schedule.matches(timestamp: ts) { return i }
            return -1
        }
    }

    internal struct ModelAccumulator: Sendable {
        let modelSlot: Int32
        var minResolvedDisplaySlot: Int32 = -1, minRequestDisplaySlot: Int32 = -1, minResolvedProviderSlot: Int32 = -1
        var requestCount = 0, speedSampleCount = 0, estSpeedSampleCount = 0, pricedRequestCount = 0, unpricedRequestCount = 0
        var inputTokens: Int64 = 0, outputTokens: Int64 = 0, thinkingTokens: Int64 = 0, cacheReadTokens: Int64 = 0, cacheWrite5mTokens: Int64 = 0, cacheWrite1hTokens: Int64 = 0
        var decodeOutputSum: Int64 = 0, decodeStreamingMsSum: Int64 = 0, e2eOutputSum: Int64 = 0, e2eTotalMsSum: Int64 = 0
        var hasCacheActivity = false, hasExplicitCacheFields = false, hasLatestPricedTimestamp = false
        var tierMask: UInt8 = 0; var latestPricedTimestampRef = 0.0; var ttftSamples: [Int64] = []; var totalCostUSD = FastDecimalSum()

        @inline(__always) private static func pickMin(_ cur: inout Int32, _ cand: Int32, _ table: [String]) {
            if cand >= 0 && cand != cur && (cur < 0 || table[Int(cand)] < table[Int(cur)]) { cur = cand }
        }
        mutating func appendRow(_ r: PreparedTurnRow, rare: RareTurnDecimals?, catalogs: SlotCatalogs, collectTTFT: Bool = true) {
            requestCount += 1
            UsageAggregator.satAdd(&inputTokens, r.inputTokens); UsageAggregator.satAdd(&outputTokens, r.outputTokens); UsageAggregator.satAdd(&thinkingTokens, r.thinkingTokens)
            UsageAggregator.satAdd(&cacheReadTokens, r.cacheReadTokens); UsageAggregator.satAdd(&cacheWrite5mTokens, r.cacheWrite5mTokens); UsageAggregator.satAdd(&cacheWrite1hTokens, r.cacheWrite1hTokens)
            if r.cacheReadTokens > 0 || r.cacheWrite5mTokens > 0 || r.cacheWrite1hTokens > 0 { hasCacheActivity = true }
            if r.hasExplicitCacheFields { hasExplicitCacheFields = true }
            if r.qualifiedStreamingMs >= 0 { UsageAggregator.satAdd(&decodeOutputSum, max(0, r.outputTokens - 1)); UsageAggregator.satAdd(&decodeStreamingMsSum, r.qualifiedStreamingMs); speedSampleCount += 1 }
            if r.qualifiedE2EDurationMs > 0 { UsageAggregator.satAdd(&e2eOutputSum, r.outputTokens); UsageAggregator.satAdd(&e2eTotalMsSum, r.qualifiedE2EDurationMs); estSpeedSampleCount += 1 }
            if collectTTFT && r.ttftMs >= 0 { ttftSamples.append(r.ttftMs) }
            if minResolvedDisplaySlot < 0 { Self.pickMin(&minRequestDisplaySlot, r.requestDisplaySlot, catalogs.displayNames) }
            if r.isPriced && r.pricingTierBit != 0 {
                if let rare { totalCostUSD.addExact(rare.totalUSD) } else { totalCostUSD.addPico(r.totalCostPico) }
                pricedRequestCount += 1; tierMask |= r.pricingTierBit
                if r.hasTimestamp && (!hasLatestPricedTimestamp || r.timestampRef > latestPricedTimestampRef) { hasLatestPricedTimestamp = true; latestPricedTimestampRef = r.timestampRef }
                Self.pickMin(&minResolvedDisplaySlot, r.resolvedDisplaySlot, catalogs.displayNames); Self.pickMin(&minResolvedProviderSlot, r.resolvedProviderSlot, catalogs.providerIDs)
            } else { unpricedRequestCount += 1 }
        }
        mutating func merge(_ o: ModelAccumulator, catalogs: SlotCatalogs) {
            requestCount += o.requestCount; speedSampleCount += o.speedSampleCount; estSpeedSampleCount += o.estSpeedSampleCount; unpricedRequestCount += o.unpricedRequestCount
            UsageAggregator.satAdd(&inputTokens, o.inputTokens); UsageAggregator.satAdd(&outputTokens, o.outputTokens); UsageAggregator.satAdd(&thinkingTokens, o.thinkingTokens)
            UsageAggregator.satAdd(&cacheReadTokens, o.cacheReadTokens); UsageAggregator.satAdd(&cacheWrite5mTokens, o.cacheWrite5mTokens); UsageAggregator.satAdd(&cacheWrite1hTokens, o.cacheWrite1hTokens)
            UsageAggregator.satAdd(&decodeOutputSum, o.decodeOutputSum); UsageAggregator.satAdd(&decodeStreamingMsSum, o.decodeStreamingMsSum)
            UsageAggregator.satAdd(&e2eOutputSum, o.e2eOutputSum); UsageAggregator.satAdd(&e2eTotalMsSum, o.e2eTotalMsSum)
            if o.hasCacheActivity { hasCacheActivity = true }; if o.hasExplicitCacheFields { hasExplicitCacheFields = true }
            if !o.ttftSamples.isEmpty { ttftSamples.append(contentsOf: o.ttftSamples) }
            if minResolvedDisplaySlot < 0 { Self.pickMin(&minRequestDisplaySlot, o.minRequestDisplaySlot, catalogs.displayNames) }
            if o.pricedRequestCount > 0 { totalCostUSD.add(o.totalCostUSD); pricedRequestCount += o.pricedRequestCount }
            tierMask |= o.tierMask
            if o.hasLatestPricedTimestamp && (!hasLatestPricedTimestamp || o.latestPricedTimestampRef > latestPricedTimestampRef) { hasLatestPricedTimestamp = true; latestPricedTimestampRef = o.latestPricedTimestampRef }
            Self.pickMin(&minResolvedDisplaySlot, o.minResolvedDisplaySlot, catalogs.displayNames); Self.pickMin(&minResolvedProviderSlot, o.minResolvedProviderSlot, catalogs.providerIDs)
        }
        @inline(__always) mutating func applySpeedPatch(_ p: UsageAggregator.SpeedBlockPatch) -> Bool {
            let dOut = decodeOutputSum &+ p.decodeOutputDelta, dMs = decodeStreamingMsSum &+ p.decodeMsDelta
            let eOut = e2eOutputSum &+ p.e2eOutputDelta, eMs = e2eTotalMsSum &+ p.e2eMsDelta
            if decodeOutputSum >= (1 << 60) || decodeStreamingMsSum >= (1 << 60) || e2eOutputSum >= (1 << 60) || e2eTotalMsSum >= (1 << 60) || dOut < 0 || dMs < 0 || eOut < 0 || eMs < 0 { return false }
            decodeOutputSum = dOut; decodeStreamingMsSum = dMs; speedSampleCount += p.decodeCountDelta; e2eOutputSum = eOut; e2eTotalMsSum = eMs; estSpeedSampleCount += p.e2eCountDelta; return true
        }
    }

    internal struct TimeBucketAccumulator: Sendable {
        let slot: Int32; var daySlot: Int32 { slot }; var hourSlot: Int32 { slot }
        var requestCount = 0, pricedRequestCount = 0, unpricedRequestCount = 0, longContextRequestCount = 0
        var inputTokens: Int64 = 0, outputTokens: Int64 = 0, cacheReadTokens: Int64 = 0, cacheWriteTokens: Int64 = 0, totalTokens: Int64 = 0
        var totalCostUSD = FastDecimalSum()
        init(slot: Int32) { self.slot = slot }; init(daySlot: Int32) { self.slot = daySlot }; init(hourSlot: Int32) { self.slot = hourSlot }
        @inline(__always) mutating func appendRow(_ r: PreparedTurnRow, turnCacheWrite: Int64, rare: RareTurnDecimals?) {
            requestCount += 1
            UsageAggregator.satAdd(&inputTokens, r.inputTokens); UsageAggregator.satAdd(&outputTokens, r.outputTokens); UsageAggregator.satAdd(&cacheReadTokens, r.cacheReadTokens)
            UsageAggregator.satAdd(&cacheWriteTokens, turnCacheWrite); UsageAggregator.satAdd(&totalTokens, r.totalTokens)
            if r.usedAboveThreshold || UsageDiagnosticThresholds.isLongContext(totalPromptTokens: r.totalPromptTokens) { longContextRequestCount += 1 }
            if r.isPriced { if let rare { totalCostUSD.addExact(rare.totalUSD) } else { totalCostUSD.addPico(r.totalCostPico) }; pricedRequestCount += 1 } else { unpricedRequestCount += 1 }
        }
        mutating func merge(_ o: TimeBucketAccumulator) {
            requestCount += o.requestCount; pricedRequestCount += o.pricedRequestCount; unpricedRequestCount += o.unpricedRequestCount; longContextRequestCount += o.longContextRequestCount
            UsageAggregator.satAdd(&inputTokens, o.inputTokens); UsageAggregator.satAdd(&outputTokens, o.outputTokens); UsageAggregator.satAdd(&cacheReadTokens, o.cacheReadTokens)
            UsageAggregator.satAdd(&cacheWriteTokens, o.cacheWriteTokens); UsageAggregator.satAdd(&totalTokens, o.totalTokens)
            if o.pricedRequestCount > 0 { totalCostUSD.add(o.totalCostUSD) }
        }
    }
    internal typealias DailyAccumulator = TimeBucketAccumulator; internal typealias HourlyAccumulator = TimeBucketAccumulator

    internal struct ModelTallyGroup: Sendable {
        struct Entry: Sendable {
            let modelSlot: Int32; let effortSlot: UInt8; var displaySlot: Int32; var requestCount: Int
            var totalTokens, thinkingTokens, outputTokens: Int64; var cost: FastDecimalSum
        }
        private var single: Entry? = nil, multi: [Entry] = []

        @inline(__always) mutating func record(
            modelSlot: Int32, effortSlot: UInt8 = 0, displaySlot: Int32, requestCount: Int = 1, tokens: Int64,
            thinkingTokens: Int64 = 0, outputTokens: Int64 = 0, costSum: FastDecimalSum? = nil,
            isPriced: Bool = true, picoCost: Int64 = 0, rareCost: Decimal? = nil, catalogs: SlotCatalogs
        ) {
            if multi.isEmpty {
                if var f = single {
                    if f.modelSlot == modelSlot && f.effortSlot == effortSlot {
                        Self.acc(&f, displaySlot, requestCount, tokens, thinkingTokens, outputTokens, costSum, isPriced, picoCost, rareCost, catalogs); single = f; return
                    }
                    multi.append(f); single = nil
                } else {
                    var c = FastDecimalSum(); Self.addCost(&c, costSum, isPriced, picoCost, rareCost)
                    single = Entry(modelSlot: modelSlot, effortSlot: effortSlot, displaySlot: displaySlot, requestCount: requestCount, totalTokens: tokens, thinkingTokens: thinkingTokens, outputTokens: outputTokens, cost: c); return
                }
            }
            for i in multi.indices where multi[i].modelSlot == modelSlot && multi[i].effortSlot == effortSlot {
                Self.acc(&multi[i], displaySlot, requestCount, tokens, thinkingTokens, outputTokens, costSum, isPriced, picoCost, rareCost, catalogs); return
            }
            var c = FastDecimalSum(); Self.addCost(&c, costSum, isPriced, picoCost, rareCost)
            multi.append(Entry(modelSlot: modelSlot, effortSlot: effortSlot, displaySlot: displaySlot, requestCount: requestCount, totalTokens: tokens, thinkingTokens: thinkingTokens, outputTokens: outputTokens, cost: c))
        }
        @inline(__always) private static func addCost(_ dst: inout FastDecimalSum, _ sum: FastDecimalSum?, _ priced: Bool, _ pico: Int64, _ rare: Decimal?) {
            if let sum { dst.add(sum) } else if priced { if let rare { dst.addExact(rare) } else { dst.addPico(pico) } }
        }
        @inline(__always) private static func acc(
            _ e: inout Entry, _ dSlot: Int32, _ reqs: Int, _ tok: Int64, _ think: Int64, _ out: Int64,
            _ sum: FastDecimalSum?, _ priced: Bool, _ pico: Int64, _ rare: Decimal?, _ catalogs: SlotCatalogs
        ) {
            e.requestCount += reqs; UsageAggregator.satAdd(&e.totalTokens, tok); UsageAggregator.satAdd(&e.thinkingTokens, think); UsageAggregator.satAdd(&e.outputTokens, out)
            addCost(&e.cost, sum, priced, pico, rare)
            if dSlot != e.displaySlot && catalogs.displayNames[Int(dSlot)] < catalogs.displayNames[Int(e.displaySlot)] { e.displaySlot = dSlot }
        }
        private static func isBefore(_ l: Entry, _ r: Entry, catalogs: SlotCatalogs) -> Bool {
            let cmp = l.cost.compareCost(to: r.cost); if cmp != .orderedSame { return cmp == .orderedDescending }
            if l.totalTokens != r.totalTokens { return l.totalTokens > r.totalTokens }
            let lf = catalogs.models[Int(l.modelSlot)].canonicalFamilyID, rf = catalogs.models[Int(r.modelSlot)].canonicalFamilyID
            return lf != rf ? (lf < rf) : (l.effortSlot < r.effortSlot)
        }
        func singleEntry() -> Entry? { multi.isEmpty ? single : nil }
        func orderedEntries(catalogs: SlotCatalogs) -> [Entry] {
            if let s = single, multi.isEmpty { return [s] }
            return multi.sorted { Self.isBefore($0, $1, catalogs: catalogs) }
        }
        func topEntry(catalogs: SlotCatalogs) -> Entry? {
            if let s = single, multi.isEmpty { return s }
            return multi.min { Self.isBefore($0, $1, catalogs: catalogs) }
        }
        mutating func merge(_ o: ModelTallyGroup, catalogs: SlotCatalogs) {
            if let s = o.single { record(modelSlot: s.modelSlot, effortSlot: s.effortSlot, displaySlot: s.displaySlot, requestCount: s.requestCount, tokens: s.totalTokens, thinkingTokens: s.thinkingTokens, outputTokens: s.outputTokens, costSum: s.cost, catalogs: catalogs); return }
            for e in o.multi { record(modelSlot: e.modelSlot, effortSlot: e.effortSlot, displaySlot: e.displaySlot, requestCount: e.requestCount, tokens: e.totalTokens, thinkingTokens: e.thinkingTokens, outputTokens: e.outputTokens, costSum: e.cost, catalogs: catalogs) }
        }
    }

    internal struct FinalizedSlotModelTally { let modelSlot, displaySlot: Int32; let cost: Decimal; let costSum: FastDecimalSum; let tokens: Int64 }

    internal struct SubagentAccumulator: Sendable {
        let subagentSlot: Int32; var requestCount = 0
        var totalTokens: Int64 = 0, cacheEligibleReadTokens: Int64 = 0, cacheEligiblePromptTokens: Int64 = 0
        var totalCostUSD = FastDecimalSum(); var modelGroup = ModelTallyGroup()

        mutating func appendRow(_ r: PreparedTurnRow, rare: RareTurnDecimals?, catalogs: SlotCatalogs) {
            modelGroup.record(modelSlot: r.modelSlot, displaySlot: r.requestDisplaySlot, tokens: r.totalTokens, isPriced: r.isPriced, picoCost: r.totalCostPico, rareCost: rare?.totalUSD, catalogs: catalogs)
            requestCount += 1; UsageAggregator.satAdd(&totalTokens, r.totalTokens)
            if r.isPriced { if let rare { totalCostUSD.addExact(rare.totalUSD) } else { totalCostUSD.addPico(r.totalCostPico) } }
            if r.hasCacheHitRate { UsageAggregator.satAdd(&cacheEligibleReadTokens, r.cacheReadTokens); UsageAggregator.satAdd(&cacheEligiblePromptTokens, r.totalPromptTokens) }
        }
        func orderedModels(totalCost _: Decimal, catalogs: SlotCatalogs) -> [FinalizedSlotModelTally] {
            if let e = modelGroup.singleEntry() {
                return [FinalizedSlotModelTally(modelSlot: e.modelSlot, displaySlot: e.displaySlot, cost: e.cost.toDecimal(), costSum: e.cost, tokens: e.totalTokens)]
            }
            return modelGroup.orderedEntries(catalogs: catalogs).map { FinalizedSlotModelTally(modelSlot: $0.modelSlot, displaySlot: $0.displaySlot, cost: $0.cost.toDecimal(), costSum: $0.cost, tokens: $0.totalTokens) }
        }
        mutating func merge(_ o: SubagentAccumulator, catalogs: SlotCatalogs) {
            requestCount += o.requestCount; UsageAggregator.satAdd(&totalTokens, o.totalTokens); totalCostUSD.add(o.totalCostUSD)
            UsageAggregator.satAdd(&cacheEligibleReadTokens, o.cacheEligibleReadTokens); UsageAggregator.satAdd(&cacheEligiblePromptTokens, o.cacheEligiblePromptTokens)
            modelGroup.merge(o.modelGroup, catalogs: catalogs)
        }
    }

    internal struct SessionTreeAccumulator: Sendable {
        let sessionSlot: Int32; var hasTimestamp = false; var startedAtRef = 0.0, lastActivityAtRef = 0.0
        var rootRequestCount = 0, subagentRequestCount = 0, pricedRequestCount = 0, unpricedRequestCount = 0, longContextRequestCount = 0
        var totalTokens: Int64 = 0, totalPromptTokens: Int64 = 0, totalOutputTokens: Int64 = 0, totalThinkingTokens: Int64 = 0
        var freshInputTokens: Int64 = 0, cacheReadTokens: Int64 = 0, cacheWriteTokens: Int64 = 0, maxPromptTokens: Int64 = 0
        var pricedFreshInputTokens: Int64 = 0, pricedCacheReadTokens: Int64 = 0, pricedCacheWriteTokens: Int64 = 0, pricedOutputTokens: Int64 = 0, pricedThinkingTokens: Int64 = 0
        var cacheEligibleReadTokens: Int64 = 0, cacheEligiblePromptTokens: Int64 = 0
        var rootCostUSD = FastDecimalSum(), subagentCostUSD = FastDecimalSum()
        var freshInputCostUSD = FastDecimalSum(), cacheReadCostUSD = FastDecimalSum(), cacheWriteCostUSD = FastDecimalSum(), outputCostUSD = FastDecimalSum(), cacheNetSavingsUSD = FastDecimalSum()
        var rootSurfaceVotes: ConversationTreeResolver.SurfaceVotes = (0, 0, 0, 0), allSurfaceVotes: ConversationTreeResolver.SurfaceVotes = (0, 0, 0, 0)
        var modelGroup = ModelTallyGroup(), sliceGroup = ModelTallyGroup(); var subagentLocalIndices: [Int32] = [], stepRecordIndices: [Int32] = []

        mutating func appendRow(recordIndex: Int32, row r: PreparedTurnRow, isSubagent: Bool, rare: RareTurnDecimals?, catalogs: SlotCatalogs, collectStep: Bool = true) {
            modelGroup.record(modelSlot: r.modelSlot, displaySlot: r.requestDisplaySlot, tokens: r.totalTokens, isPriced: r.isPriced, picoCost: r.totalCostPico, rareCost: rare?.totalUSD, catalogs: catalogs)
            sliceGroup.record(modelSlot: r.modelSlot, effortSlot: r.effortSlot, displaySlot: r.requestDisplaySlot, tokens: r.totalTokens, thinkingTokens: r.thinkingTokens, outputTokens: r.outputTokens, isPriced: r.isPriced, picoCost: r.totalCostPico, rareCost: rare?.totalUSD, catalogs: catalogs)
            if isSubagent { subagentRequestCount += 1; if r.isPriced { if let rare { subagentCostUSD.addExact(rare.totalUSD) } else { subagentCostUSD.addPico(r.totalCostPico) } } }
            else { rootRequestCount += 1; if r.isPriced { if let rare { rootCostUSD.addExact(rare.totalUSD) } else { rootCostUSD.addPico(r.totalCostPico) } } }
            let rowCW = UsageTokenLimits.saturatingAdd(r.cacheWrite5mTokens, r.cacheWrite1hTokens)
            UsageAggregator.satAdd(&totalTokens, r.totalTokens); UsageAggregator.satAdd(&totalPromptTokens, r.totalPromptTokens); UsageAggregator.satAdd(&totalOutputTokens, r.outputTokens); UsageAggregator.satAdd(&totalThinkingTokens, r.thinkingTokens)
            UsageAggregator.satAdd(&freshInputTokens, r.inputTokens); UsageAggregator.satAdd(&cacheReadTokens, r.cacheReadTokens); UsageAggregator.satAdd(&cacheWriteTokens, rowCW)
            if r.totalPromptTokens > maxPromptTokens { maxPromptTokens = r.totalPromptTokens }
            if r.isPriced {
                pricedRequestCount += 1
                UsageAggregator.satAdd(&pricedFreshInputTokens, r.inputTokens); UsageAggregator.satAdd(&pricedCacheReadTokens, r.cacheReadTokens); UsageAggregator.satAdd(&pricedCacheWriteTokens, rowCW)
                UsageAggregator.satAdd(&pricedOutputTokens, r.outputTokens); UsageAggregator.satAdd(&pricedThinkingTokens, r.thinkingTokens)
                if let rare { freshInputCostUSD.addExact(rare.inputUSD); cacheReadCostUSD.addExact(rare.cacheReadUSD); cacheWriteCostUSD.addExact(rare.cacheWriteUSD); outputCostUSD.addExact(rare.outputUSD); cacheNetSavingsUSD.addExact(rare.cacheNetSavingsUSD) }
                else { freshInputCostUSD.addPico(r.inputCostPico); cacheReadCostUSD.addPico(r.cacheReadCostPico); cacheWriteCostUSD.addPico(r.cacheWriteCostPico); outputCostUSD.addPico(r.outputCostPico); cacheNetSavingsUSD.addPico(r.cacheNetSavingsPico) }
            } else { unpricedRequestCount += 1 }
            if r.usedAboveThreshold { longContextRequestCount += 1 }
            if r.hasCacheHitRate { UsageAggregator.satAdd(&cacheEligibleReadTokens, r.cacheReadTokens); UsageAggregator.satAdd(&cacheEligiblePromptTokens, r.totalPromptTokens) }
            if r.hasTimestamp { let t = r.timestampRef; if !hasTimestamp { hasTimestamp = true; startedAtRef = t; lastActivityAtRef = t } else { if t < startedAtRef { startedAtRef = t }; if t > lastActivityAtRef { lastActivityAtRef = t } } }
            switch r.surfaceCode {
            case 1: allSurfaceVotes.antigravity += 1; if !isSubagent { rootSurfaceVotes.antigravity += 1 }
            case 2: allSurfaceVotes.cli += 1; if !isSubagent { rootSurfaceVotes.cli += 1 }
            case 3: allSurfaceVotes.ide += 1; if !isSubagent { rootSurfaceVotes.ide += 1 }
            case 4: allSurfaceVotes.acp += 1; if !isSubagent { rootSurfaceVotes.acp += 1 }
            default: break
            }
            if collectStep { stepRecordIndices.append(recordIndex) }
        }

        mutating func merge(_ o: SessionTreeAccumulator, catalogs: SlotCatalogs) {
            if o.hasTimestamp {
                if !hasTimestamp { hasTimestamp = true; startedAtRef = o.startedAtRef; lastActivityAtRef = o.lastActivityAtRef }
                else { if o.startedAtRef < startedAtRef { startedAtRef = o.startedAtRef }; if o.lastActivityAtRef > lastActivityAtRef { lastActivityAtRef = o.lastActivityAtRef } }
            }
            rootRequestCount += o.rootRequestCount; subagentRequestCount += o.subagentRequestCount; pricedRequestCount += o.pricedRequestCount; unpricedRequestCount += o.unpricedRequestCount; longContextRequestCount += o.longContextRequestCount
            UsageAggregator.satAdd(&totalTokens, o.totalTokens); UsageAggregator.satAdd(&totalPromptTokens, o.totalPromptTokens); UsageAggregator.satAdd(&totalOutputTokens, o.totalOutputTokens); UsageAggregator.satAdd(&totalThinkingTokens, o.totalThinkingTokens)
            UsageAggregator.satAdd(&freshInputTokens, o.freshInputTokens); UsageAggregator.satAdd(&cacheReadTokens, o.cacheReadTokens); UsageAggregator.satAdd(&cacheWriteTokens, o.cacheWriteTokens)
            UsageAggregator.satAdd(&pricedFreshInputTokens, o.pricedFreshInputTokens); UsageAggregator.satAdd(&pricedCacheReadTokens, o.pricedCacheReadTokens); UsageAggregator.satAdd(&pricedCacheWriteTokens, o.pricedCacheWriteTokens)
            UsageAggregator.satAdd(&pricedOutputTokens, o.pricedOutputTokens); UsageAggregator.satAdd(&pricedThinkingTokens, o.pricedThinkingTokens)
            UsageAggregator.satAdd(&cacheEligibleReadTokens, o.cacheEligibleReadTokens); UsageAggregator.satAdd(&cacheEligiblePromptTokens, o.cacheEligiblePromptTokens)
            rootCostUSD.add(o.rootCostUSD); subagentCostUSD.add(o.subagentCostUSD); freshInputCostUSD.add(o.freshInputCostUSD); cacheReadCostUSD.add(o.cacheReadCostUSD)
            cacheWriteCostUSD.add(o.cacheWriteCostUSD); outputCostUSD.add(o.outputCostUSD); cacheNetSavingsUSD.add(o.cacheNetSavingsUSD)
            if o.maxPromptTokens > maxPromptTokens { maxPromptTokens = o.maxPromptTokens }
            rootSurfaceVotes = (rootSurfaceVotes.0 + o.rootSurfaceVotes.0, rootSurfaceVotes.1 + o.rootSurfaceVotes.1, rootSurfaceVotes.2 + o.rootSurfaceVotes.2, rootSurfaceVotes.3 + o.rootSurfaceVotes.3)
            allSurfaceVotes = (allSurfaceVotes.0 + o.allSurfaceVotes.0, allSurfaceVotes.1 + o.allSurfaceVotes.1, allSurfaceVotes.2 + o.allSurfaceVotes.2, allSurfaceVotes.3 + o.allSurfaceVotes.3)
            modelGroup.merge(o.modelGroup, catalogs: catalogs); sliceGroup.merge(o.sliceGroup, catalogs: catalogs)
        }

        func orderedModelSlices(totalCost _: Decimal, totalCostDouble: Double, catalogs: SlotCatalogs) -> [UsageSessionModelSlice] {
            @inline(__always) func makeSlice(_ item: ModelTallyGroup.Entry) -> UsageSessionModelSlice {
                UsageSessionModelSlice(canonicalModelID: catalogs.models[Int(item.modelSlot)].canonicalFamilyID, displayName: catalogs.displayNames[Int(item.displaySlot)], effortTier: UsageEffortTier.fromSlotIndex(item.effortSlot), requestCount: item.requestCount, totalTokens: item.totalTokens, estimatedCostUSD: item.cost.toDecimal(), costShare: totalCostDouble > 0 ? min(max(item.cost.toDoubleFast() / totalCostDouble, 0.0), 1.0) : 0.0, thinkingTokens: item.thinkingTokens, outputTokens: item.outputTokens)
            }
            if let item = sliceGroup.singleEntry() { return [makeSlice(item)] }
            return sliceGroup.orderedEntries(catalogs: catalogs).map(makeSlice)
        }
        func orderedModels(totalCost _: Decimal, catalogs: SlotCatalogs) -> [FinalizedSlotModelTally] {
            if let e = modelGroup.singleEntry() {
                return [FinalizedSlotModelTally(modelSlot: e.modelSlot, displaySlot: e.displaySlot, cost: e.cost.toDecimal(), costSum: e.cost, tokens: e.totalTokens)]
            }
            return modelGroup.orderedEntries(catalogs: catalogs).map { FinalizedSlotModelTally(modelSlot: $0.modelSlot, displaySlot: $0.displaySlot, cost: $0.cost.toDecimal(), costSum: $0.cost, tokens: $0.totalTokens) }
        }
    }

    internal struct WorkspaceAccumulator {
        let workspaceSlot: Int32; var sessionCount = 0, subagentCount = 0, requestCount = 0, longContextRequestCount = 0, pricedRequestCount = 0, unpricedRequestCount = 0
        var totalTokens: Int64 = 0, cacheEligibleReadTokens: Int64 = 0, cacheEligiblePromptTokens: Int64 = 0
        var totalCostUSD = FastDecimalSum(), cacheNetSavingsUSD = FastDecimalSum(); var modelGroup = ModelTallyGroup()

        mutating func appendSession(subagentCount: Int, requestCount: Int, longContextRequestCount: Int, pricedRequestCount: Int, unpricedRequestCount: Int, totalTokens: Int64, rootCost: FastDecimalSum, subagentCost: FastDecimalSum, cacheNetSavings: FastDecimalSum, cacheEligibleRead: Int64, cacheEligiblePrompt: Int64, orderedModels: [FinalizedSlotModelTally], catalogs: SlotCatalogs) {
            self.sessionCount += 1; self.subagentCount += subagentCount; self.requestCount += requestCount; self.longContextRequestCount += longContextRequestCount
            self.pricedRequestCount += pricedRequestCount; self.unpricedRequestCount += unpricedRequestCount
            UsageAggregator.satAdd(&self.totalTokens, totalTokens); self.totalCostUSD.add(rootCost); self.totalCostUSD.add(subagentCost); self.cacheNetSavingsUSD.add(cacheNetSavings)
            UsageAggregator.satAdd(&self.cacheEligibleReadTokens, cacheEligibleRead); UsageAggregator.satAdd(&self.cacheEligiblePromptTokens, cacheEligiblePrompt)
            for m in orderedModels { modelGroup.record(modelSlot: m.modelSlot, displaySlot: m.displaySlot, tokens: m.tokens, costSum: m.costSum, catalogs: catalogs) }
        }
        func topModelDisplayName(catalogs: SlotCatalogs) -> String? { modelGroup.topEntry(catalogs: catalogs).map { catalogs.displayNames[Int($0.displaySlot)] } }
    }

    internal struct EffortAccumulator: Sendable {
        var requestCount = 0, pricedRequestCount = 0, unpricedRequestCount = 0, thinkingReportedRequestCount = 0, longContextRequestCount = 0
        var totalTokens: Int64 = 0, inputTokens: Int64 = 0, outputTokens: Int64 = 0, thinkingTokens: Int64 = 0, cacheReadTokens: Int64 = 0, cacheWriteTokens: Int64 = 0
        var totalCostUSD = FastDecimalSum(), cacheNetSavingsUSD = FastDecimalSum()

        @inline(__always) mutating func appendRow(_ r: PreparedTurnRow, turnCacheWrite: Int64, rare: RareTurnDecimals?) {
            requestCount += 1; if r.hasThinkingTokens { thinkingReportedRequestCount += 1 }; if r.usedAboveThreshold { longContextRequestCount += 1 }
            UsageAggregator.satAdd(&totalTokens, r.totalTokens); UsageAggregator.satAdd(&inputTokens, r.inputTokens); UsageAggregator.satAdd(&outputTokens, r.outputTokens)
            UsageAggregator.satAdd(&thinkingTokens, r.thinkingTokens); UsageAggregator.satAdd(&cacheReadTokens, r.cacheReadTokens); UsageAggregator.satAdd(&cacheWriteTokens, turnCacheWrite)
            if r.isPriced { pricedRequestCount += 1; if let rare { totalCostUSD.addExact(rare.totalUSD); cacheNetSavingsUSD.addExact(rare.cacheNetSavingsUSD) } else { totalCostUSD.addPico(r.totalCostPico); cacheNetSavingsUSD.addPico(r.cacheNetSavingsPico) } }
            else { unpricedRequestCount += 1 }
        }
        mutating func merge(_ o: EffortAccumulator) {
            requestCount += o.requestCount; pricedRequestCount += o.pricedRequestCount; unpricedRequestCount += o.unpricedRequestCount; thinkingReportedRequestCount += o.thinkingReportedRequestCount; longContextRequestCount += o.longContextRequestCount
            UsageAggregator.satAdd(&totalTokens, o.totalTokens); UsageAggregator.satAdd(&inputTokens, o.inputTokens); UsageAggregator.satAdd(&outputTokens, o.outputTokens)
            UsageAggregator.satAdd(&thinkingTokens, o.thinkingTokens); UsageAggregator.satAdd(&cacheReadTokens, o.cacheReadTokens); UsageAggregator.satAdd(&cacheWriteTokens, o.cacheWriteTokens)
            if o.pricedRequestCount > 0 { totalCostUSD.add(o.totalCostUSD); cacheNetSavingsUSD.add(o.cacheNetSavingsUSD) }
        }
    }
    internal typealias SurfaceAccumulator = EffortAccumulator

    internal struct MatrixCellAccumulator: Sendable {
        var requestCount = 0, pricedRequestCount = 0, unpricedRequestCount = 0; var totalTokens: Int64 = 0; var totalCostUSD = FastDecimalSum()
        @inline(__always) mutating func appendRow(_ r: PreparedTurnRow, rare: RareTurnDecimals?) {
            requestCount += 1; UsageAggregator.satAdd(&totalTokens, r.totalTokens)
            if r.isPriced { pricedRequestCount += 1; if let rare { totalCostUSD.addExact(rare.totalUSD) } else { totalCostUSD.addPico(r.totalCostPico) } } else { unpricedRequestCount += 1 }
        }
        @inline(__always) mutating func merge(_ o: MatrixCellAccumulator) {
            requestCount += o.requestCount; pricedRequestCount += o.pricedRequestCount; unpricedRequestCount += o.unpricedRequestCount
            UsageAggregator.satAdd(&totalTokens, o.totalTokens); if o.pricedRequestCount > 0 { totalCostUSD.add(o.totalCostUSD) }
        }
    }

    @inline(__always) internal static func surfaceSlotIndex(for surface: UsageClientSurface) -> UInt8 {
        switch surface { case .antigravity: 0; case .antigravityCLI: 1; case .antigravityIDE: 2; case .antigravityACP: 3; case .unknown: 4 }
    }
    @inline(__always) internal static func surfaceFromSlotIndex(_ slot: UInt8) -> UsageClientSurface {
        switch slot { case 0: .antigravity; case 1: .antigravityCLI; case 2: .antigravityIDE; case 3: .antigravityACP; default: .unknown }
    }

    @inline(__always) internal static func floorDiv(_ a: Int64, _ b: Int64) -> Int64 { let q = a / b, r = a % b; return r < 0 ? (q - 1) : q }
    @inline(__always) internal static func epochHourIndex(for date: Date) -> Int64 {
        let t = date.timeIntervalSince1970; guard t.isFinite else { return 0 }
        return floorDiv(Int64(floor(min(max(t, -62_135_596_800.0), 253_402_300_799.0))), 3_600)
    }
    @inline(__always) internal static func unixDaysFromCivilDate(year: Int, month: Int, day: Int) -> Int64 {
        var y = Int64(year); let m = Int64(month), d = Int64(day); y -= (m <= 2 ? 1 : 0)
        let era = (y >= 0 ? y : y - 399) / 400, yoe = y - era * 400
        let doy = (153 * (m + (m > 2 ? -3 : 9)) + 2) / 5 + d - 1, doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146_097 + doe - 719_468
    }
    @inline(__always) internal static func civilDateFromUnixDays(_ z: Int64) -> (year: Int, month: Int, day: Int) {
        let zAdj = z + 719_468, era = (zAdj >= 0 ? zAdj : zAdj - 146_096) / 146_097, doe = zAdj - era * 146_097
        let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365, y = yoe + era * 400
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100), mp = (5 * doy + 2) / 153
        let d = doy - (153 * mp + 2) / 5 + 1, m = mp + (mp < 10 ? 3 : -9)
        return (Int(y + (m <= 2 ? 1 : 0)), Int(m), Int(d))
    }
    @inline(__always) internal static func weekdayMon0FromUnixDays(_ z: Int64) -> Int { Int(((z + 3) % 7 + 7) % 7) }
    @inline(__always) private static func sqrtIntensity(_ v: Double, _ maxV: Double) -> Int {
        guard v > 0, maxV > 0 else { return 0 }; let r = sqrt(v / maxV)
        return r <= 0.25 ? 1 : (r <= 0.50 ? 2 : (r <= 0.75 ? 3 : 4))
    }
    @inline(__always) internal static func intensityBucket(tokens: Int64, maxTokens: Int64) -> Int { sqrtIntensity(Double(tokens), Double(maxTokens)) }
    @inline(__always) internal static func costIntensityBucket(costUSD: Decimal, maxCostUSD: Decimal, pricedCount: Int) -> Int {
        pricedCount > 0 ? sqrtIntensity(decimalToDouble(costUSD), decimalToDouble(maxCostUSD)) : 0
    }

    internal enum TrendPaddingWindow {
        case hourly(start: Date, endInclusive: Date), daily(start: Date, endInclusive: Date)
        static func forTimeRange(_ timeRange: UsageTimeRange, cutoffDate: Date?, now: Date) -> TrendPaddingWindow? {
            guard let cutoffDate else { return nil }
            switch timeRange { case .day24h: return .hourly(start: cutoffDate, endInclusive: now); case .days7, .days30: return .daily(start: cutoffDate, endInclusive: now); case .all: return nil }
        }
        static func forPreset(_ preset: UsageRangePreset, cutoffDate: Date?, now: Date, calendar: Calendar) -> TrendPaddingWindow? {
            guard let cutoffDate else { return nil }
            switch preset { case .today: return .hourly(start: calendar.startOfDay(for: now), endInclusive: now); case .last24h: return .hourly(start: cutoffDate, endInclusive: now); case .days7, .days14, .days30: return .daily(start: cutoffDate, endInclusive: now); case .all: return nil }
        }
        static func forCustomRange(_ range: UsageCustomDateRange, now _: Date, calendar: Calendar) -> TrendPaddingWindow? {
            guard let interval = range.dateInterval(calendar: calendar) else { return nil }
            let last = interval.end.addingTimeInterval(-1)
            return range.usesHourlyTrend ? .hourly(start: interval.start, endInclusive: last) : .daily(start: interval.start, endInclusive: last)
        }
    }

    internal struct WindowBoundsInfo {
        let startCivil, endCivilInclusive, startHourTotal, endHourTotalInclusive: Int64?; let restrictHours: Bool
        static let unbounded = WindowBoundsInfo(startCivil: nil, endCivilInclusive: nil, startHourTotal: nil, endHourTotalInclusive: nil, restrictHours: false)
        static let empty = WindowBoundsInfo(startCivil: 1, endCivilInclusive: 0, startHourTotal: 1, endHourTotalInclusive: 0, restrictHours: true)
        static func from(cutoffDate: Date?, now: Date, calendar: Calendar) -> WindowBoundsInfo { cutoffDate.map { fromInterval(start: $0, endInclusive: now, calendar: calendar) } ?? .unbounded }
        static func from(interval: DateInterval?, calendar: Calendar) -> WindowBoundsInfo {
            guard let interval, interval.end > interval.start else { return .empty }
            return fromInterval(start: interval.start, endInclusive: interval.end.addingTimeInterval(-1), calendar: calendar)
        }
        private static func fromInterval(start: Date, endInclusive: Date, calendar: Calendar) -> WindowBoundsInfo {
            guard start <= endInclusive else { return .empty }
            let sC = calendar.dateComponents([.year, .month, .day, .hour], from: start), eC = calendar.dateComponents([.year, .month, .day, .hour], from: endInclusive)
            let sCiv = unixDaysFromCivilDate(year: sC.year ?? 1970, month: sC.month ?? 1, day: sC.day ?? 1)
            let eCiv = unixDaysFromCivilDate(year: eC.year ?? 1970, month: eC.month ?? 1, day: eC.day ?? 1)
            return WindowBoundsInfo(startCivil: sCiv, endCivilInclusive: eCiv, startHourTotal: sCiv * 24 + Int64(min(max(sC.hour ?? 0, 0), 23)), endHourTotalInclusive: eCiv * 24 + Int64(min(max(eC.hour ?? 0, 0), 23)), restrictHours: endInclusive.timeIntervalSince(start) < 7.0 * 86_400.0)
        }
    }

    @inline(__always) private static func localMidnightDate(forCivilDay civilDay: Int64, timeZone: TimeZone, fixedOffsetSeconds: Double?) -> Date {
        let utcSec = Double(civilDay) * 86_400.0; if let fixedOffsetSeconds { return Date(timeIntervalSince1970: utcSec - fixedOffsetSeconds) }
        let o1 = timeZone.secondsFromGMT(for: Date(timeIntervalSince1970: utcSec)), cand = Date(timeIntervalSince1970: utcSec - Double(o1)), o2 = timeZone.secondsFromGMT(for: cand)
        return o2 == o1 ? cand : Date(timeIntervalSince1970: utcSec - Double(o2))
    }

    @inline(__always) private static func fixedOffsetIfKnownUTC(_ tz: TimeZone, referenceNow: Date, approxAfter: Date) -> Double? {
        let id = tz.identifier; if id == "UTC" || id == "GMT" || id == "Etc/UTC" || id == "Etc/GMT" { return 0.0 }
        return tz.nextDaylightSavingTimeTransition(after: approxAfter) == nil ? Double(tz.secondsFromGMT(for: referenceNow)) : nil
    }

    private struct CalendarGridDaySource { let civilDayNumber: Int64; let dayKey: String; let dayStart: Date; let requestCount, pricedRequestCount, unpricedRequestCount: Int; let totalTokens: Int64; let totalCostUSD: FastDecimalSum }
    private struct CalendarGridResult { let cells: [UsageCalendarDayCell]; let activeDayCount, currentStreakDays, longestStreakDays: Int; let peakDayID: String?; let maxDayTokens: Int64; let maxDayCostUSD: Decimal; let todayDayID: String }
    @inline(__always) private static func todayCivilComponents(for date: Date, calendar: Calendar) -> (civil: Int64, dayID: String) {
        let c = calendar.dateComponents([.year, .month, .day], from: date), y = c.year ?? 1970, m = c.month ?? 1, d = c.day ?? 1
        return (unixDaysFromCivilDate(year: y, month: m, day: d), formatISODate(year: y, month: m, day: d))
    }

    private static func buildCalendarGrid(
        weekCount: Int, sources: [CalendarGridDaySource], cutoffCivil: Int64?, endCivilInclusive: Int64?,
        markOutOfWindowAsOutsideState: Bool, previousCells: [UsageCalendarDayCell]?, previousRefDayID: String?,
        referenceNow: Date, calendar: Calendar
    ) -> CalendarGridResult {
        let (todayCivil, todayDayID) = todayCivilComponents(for: referenceNow, calendar: calendar)
        let totalCells = weekCount * 7
        let windowStartCivil = (todayCivil - Int64(weekdayMon0FromUnixDays(todayCivil))) - Int64((weekCount - 1) * 7)
        let todayOffset = Int(todayCivil - windowStartCivil)

        var idxByOffset = [Int](repeating: -1, count: totalCells)
        var maxDayTokens: Int64 = 0, maxDayCostUSD: Decimal = .zero, peakOffset = -1, peakCostDec: Decimal = .zero, peakRequests = 0
        for idx in sources.indices {
            let src = sources[idx], offset = src.civilDayNumber - windowStartCivil
            guard offset >= 0 && offset < Int64(totalCells) else { continue }
            let intOff = Int(offset); idxByOffset[intOff] = idx
            guard src.requestCount > 0 else { continue }
            let cDec = src.pricedRequestCount > 0 ? src.totalCostUSD.toDecimal() : .zero
            if src.pricedRequestCount > 0 && cDec > maxDayCostUSD { maxDayCostUSD = cDec }
            if src.totalTokens > maxDayTokens || (src.totalTokens == maxDayTokens && peakOffset >= 0 && (cDec > peakCostDec || (cDec == peakCostDec && (src.requestCount > peakRequests || (src.requestCount == peakRequests && intOff < peakOffset))))) {
                maxDayTokens = src.totalTokens; peakOffset = intOff; peakCostDec = cDec; peakRequests = src.requestCount
            }
        }

        let tz = calendar.timeZone
        let fixedOffset = fixedOffsetIfKnownUTC(tz, referenceNow: referenceNow, approxAfter: Date(timeIntervalSince1970: Double(windowStartCivil) * 86_400.0))
        let expectedStart = localMidnightDate(forCivilDay: windowStartCivil, timeZone: tz, fixedOffsetSeconds: fixedOffset)
        let canReuse = (previousRefDayID == todayDayID) && (previousCells?.count == totalCells) && (previousCells?.first?.dayStart == expectedStart)

        var cells: [UsageCalendarDayCell] = canReuse ? (previousCells ?? []) : []
        if !canReuse { cells.reserveCapacity(totalCells) }
        var activeFlags = [Bool](repeating: false, count: totalCells), activeDayCount = 0, peakDayID: String? = nil

        for offset in 0..<totalCells {
            let cellCivil = windowStartCivil + Int64(offset), weekIdx = offset / 7, weekdayIdx = offset % 7
            let isFuture = cellCivil > todayCivil
            let inWin = !isFuture && (cutoffCivil.map { cellCivil >= $0 } ?? true) && (endCivilInclusive.map { cellCivil <= $0 } ?? true)
            let emptyState: UsageHeatmapCellState = (isFuture || (markOutOfWindowAsOutsideState && !inWin)) ? .outsideWindow : .empty
            let srcIdx = idxByOffset[offset]

            if srcIdx >= 0 {
                let src = sources[srcIdx], hasReq = src.requestCount > 0; if hasReq { activeFlags[offset] = true; activeDayCount += 1; if offset == peakOffset { peakDayID = src.dayKey } }
                let costDec = (hasReq && src.pricedRequestCount > 0) ? src.totalCostUSD.toDecimal() : .zero
                let cell = UsageCalendarDayCell(id: src.dayKey, dayStart: src.dayStart, weekIndex: weekIdx, weekdayIndex: weekdayIdx, requestCount: src.requestCount, totalTokens: src.totalTokens, estimatedCostUSD: costDec, state: hasReq ? .active(intensityBucket: max(1, intensityBucket(tokens: src.totalTokens, maxTokens: maxDayTokens))) : emptyState, pricedRequestCount: src.pricedRequestCount, unpricedRequestCount: src.unpricedRequestCount, costIntensityBucket: hasReq ? costIntensityBucket(costUSD: costDec, maxCostUSD: maxDayCostUSD, pricedCount: src.pricedRequestCount) : 0, inSelectedWindow: inWin)
                if canReuse { cells[offset] = cell } else { cells.append(cell) }
            } else if canReuse, cells[offset].requestCount == 0 {
                let ex = cells[offset]
                if ex.state != emptyState || ex.inSelectedWindow != inWin || ex.totalTokens != 0 || ex.pricedRequestCount != 0 || ex.unpricedRequestCount != 0 || ex.costIntensityBucket != 0 || ex.estimatedCostUSD != .zero {
                    cells[offset] = UsageCalendarDayCell(id: ex.id, dayStart: ex.dayStart, weekIndex: weekIdx, weekdayIndex: weekdayIdx, requestCount: 0, totalTokens: 0, estimatedCostUSD: .zero, state: emptyState, inSelectedWindow: inWin)
                }
            } else {
                let (y, m, d) = civilDateFromUnixDays(cellCivil)
                let cell = UsageCalendarDayCell(id: formatISODate(year: y, month: m, day: d), dayStart: localMidnightDate(forCivilDay: cellCivil, timeZone: tz, fixedOffsetSeconds: fixedOffset), weekIndex: weekIdx, weekdayIndex: weekdayIdx, requestCount: 0, totalTokens: 0, estimatedCostUSD: .zero, state: emptyState, inSelectedWindow: inWin)
                if canReuse { cells[offset] = cell } else { cells.append(cell) }
            }
        }
        let clampedToday = min(max(todayOffset, 0), totalCells - 1); var longestStreak = 0, run = 0
        for i in 0...clampedToday { if activeFlags[i] { run += 1; if run > longestStreak { longestStreak = run } } else { run = 0 } }
        var currentStreak = 0, c: Int? = activeFlags[clampedToday] ? clampedToday : (clampedToday > 0 && activeFlags[clampedToday - 1] ? clampedToday - 1 : nil)
        while let cur = c, cur >= 0, activeFlags[cur] { currentStreak += 1; c = cur - 1 }
        return CalendarGridResult(cells: cells, activeDayCount: activeDayCount, currentStreakDays: currentStreak, longestStreakDays: longestStreak, peakDayID: peakDayID, maxDayTokens: maxDayTokens, maxDayCostUSD: maxDayCostUSD, todayDayID: todayDayID)
    }

    internal static func buildActivityMatrix(matrixCells: [MatrixCellAccumulator], timestampedTurnCount: Int, cutoffDate: Date?, now: Date, calendar: Calendar) -> UsageActivityMatrixSnapshot {
        var maxTok: Int64 = 0, maxCost: Decimal = .zero, activeCount = 0, peakIdx = -1, peakCost: Decimal = .zero, peakReqs = 0
        for idx in 0..<168 {
            let acc = matrixCells[idx]; guard acc.requestCount > 0 else { continue }; activeCount += 1
            let cDec = acc.pricedRequestCount > 0 ? acc.totalCostUSD.toDecimal() : .zero; if acc.pricedRequestCount > 0 && cDec > maxCost { maxCost = cDec }
            if acc.totalTokens > maxTok || (acc.totalTokens == maxTok && peakIdx >= 0 && (cDec > peakCost || (cDec == peakCost && acc.requestCount > peakReqs))) { maxTok = acc.totalTokens; peakIdx = idx; peakCost = cDec; peakReqs = acc.requestCount }
        }
        var restrictWin = false, m0: UInt64 = 0, m1: UInt64 = 0, m2: UInt64 = 0
        if let cutoffDate, now.timeIntervalSince(cutoffDate) < 7.0 * 86_400.0 {
            restrictWin = true; let bounds = WindowBoundsInfo.from(cutoffDate: cutoffDate, now: now, calendar: calendar)
            if let sH = bounds.startHourTotal, let eH = bounds.endHourTotalInclusive, sH <= eH {
                for h in sH...min(eH, sH + 167) { let dc = floorDiv(h, 24), bit = weekdayMon0FromUnixDays(dc) * 24 + Int(h - dc * 24); if bit < 64 { m0 |= (UInt64(1) &<< bit) } else if bit < 128 { m1 |= (UInt64(1) &<< (bit - 64)) } else { m2 |= (UInt64(1) &<< (bit - 128)) } }
            }
        }
        var cells: [UsageWeekdayHourCell] = []; cells.reserveCapacity(168)
        for idx in 0..<168 {
            let acc = matrixCells[idx], isSet = idx < 64 ? (m0 & (UInt64(1) &<< idx)) != 0 : (idx < 128 ? (m1 & (UInt64(1) &<< (idx - 64))) != 0 : (m2 & (UInt64(1) &<< (idx - 128))) != 0)
            let cDec = (acc.requestCount > 0 && acc.pricedRequestCount > 0) ? acc.totalCostUSD.toDecimal() : .zero
            cells.append(UsageWeekdayHourCell(weekdayIndex: idx / 24, hour: idx % 24, requestCount: acc.requestCount, totalTokens: acc.totalTokens, estimatedCostUSD: cDec, state: acc.requestCount > 0 ? .active(intensityBucket: max(1, intensityBucket(tokens: acc.totalTokens, maxTokens: maxTok))) : ((restrictWin && !isSet) ? .outsideWindow : .empty), pricedRequestCount: acc.pricedRequestCount, unpricedRequestCount: acc.unpricedRequestCount, costIntensityBucket: acc.requestCount > 0 ? costIntensityBucket(costUSD: cDec, maxCostUSD: maxCost, pricedCount: acc.pricedRequestCount) : 0, inSelectedWindow: !restrictWin || isSet))
        }
        return UsageActivityMatrixSnapshot(cells: cells, peakCellID: peakIdx >= 0 ? "w\(peakIdx / 24)-h\(peakIdx % 24)" : nil, maxCellTokens: maxTok, activeCellCount: activeCount, timestampedTurnCount: timestampedTurnCount)
    }

    private static func daySources(from days: [HistoricalDayRecord]) -> [CalendarGridDaySource] {
        days.map { CalendarGridDaySource(civilDayNumber: $0.civilDayNumber, dayKey: $0.dayKey, dayStart: $0.dayStart, requestCount: $0.requestCount, pricedRequestCount: $0.pricedRequestCount, unpricedRequestCount: $0.unpricedRequestCount, totalTokens: $0.totalTokens, totalCostUSD: $0.totalCostUSD) }
    }
    internal static func buildEmptyCalendarHeatmap(referenceNow: Date, calendar: Calendar = .current) -> UsageCalendarHeatmapSnapshot { buildCalendarHeatmap(fromSources: [], cutoffDate: nil, referenceNow: referenceNow, calendar: calendar) }
    internal static func buildCalendarHeatmap(days: [DailyAccumulator], dayCatalog: [DaySlotInfo], cutoffDate: Date?, referenceNow: Date, calendar: Calendar, previousHeatmap: UsageCalendarHeatmapSnapshot? = nil) -> UsageCalendarHeatmapSnapshot {
        buildCalendarHeatmap(fromSources: days.map { let info = dayCatalog[Int($0.daySlot)]; return CalendarGridDaySource(civilDayNumber: info.civilDayNumber, dayKey: info.dayKey, dayStart: info.dayStart, requestCount: $0.requestCount, pricedRequestCount: $0.pricedRequestCount, unpricedRequestCount: $0.unpricedRequestCount, totalTokens: $0.totalTokens, totalCostUSD: $0.totalCostUSD) }, cutoffDate: cutoffDate, referenceNow: referenceNow, calendar: calendar, previousHeatmap: previousHeatmap)
    }
    internal static func buildCalendarHeatmap(fromHistory days: [HistoricalDayRecord], cutoffDate: Date?, referenceNow: Date, calendar: Calendar, previousHeatmap: UsageCalendarHeatmapSnapshot? = nil) -> UsageCalendarHeatmapSnapshot {
        buildCalendarHeatmap(fromSources: daySources(from: days), cutoffDate: cutoffDate, referenceNow: referenceNow, calendar: calendar, previousHeatmap: previousHeatmap)
    }
    private static func buildCalendarHeatmap(fromSources sources: [CalendarGridDaySource], cutoffDate: Date?, referenceNow: Date, calendar: Calendar, previousHeatmap: UsageCalendarHeatmapSnapshot? = nil) -> UsageCalendarHeatmapSnapshot {
        let g = buildCalendarGrid(weekCount: UsageCalendarHeatmapSnapshot.weekCount, sources: sources, cutoffCivil: cutoffDate.map { todayCivilComponents(for: $0, calendar: calendar).civil }, endCivilInclusive: nil, markOutOfWindowAsOutsideState: true, previousCells: previousHeatmap?.cells, previousRefDayID: previousHeatmap?.referenceDayID, referenceNow: referenceNow, calendar: calendar)
        return UsageCalendarHeatmapSnapshot(cells: g.cells, activeDayCount: g.activeDayCount, currentStreakDays: g.currentStreakDays, longestStreakDays: g.longestStreakDays, peakDayID: g.peakDayID, maxDayTokens: g.maxDayTokens, windowStartDate: g.cells.first?.dayStart, referenceDayID: g.todayDayID)
    }
    internal static func buildEmptyHistoricalRhythm(referenceNow: Date, calendar: Calendar = .current) -> UsageHistoricalRhythmSnapshot {
        buildHistoricalRhythm(matrixCells: [MatrixCellAccumulator](repeating: MatrixCellAccumulator(), count: 168), days: [], timestampedTurnCount: 0, windowBounds: WindowBoundsInfo.from(cutoffDate: nil, now: referenceNow, calendar: calendar), referenceNow: referenceNow, calendar: calendar)
    }
    internal static func buildBaseWeekdayHourPairs(matrixCells: [MatrixCellAccumulator]) -> BaseWeekdayHourPairs {
        var pairReqs = [Int](repeating: 0, count: 84), pairPriced = [Int](repeating: 0, count: 84), pairUnpriced = [Int](repeating: 0, count: 84), pairTokens = [Int64](repeating: 0, count: 84), pairCosts = [Decimal](repeating: .zero, count: 84)
        var maxTok: Int64 = 0, maxCost: Decimal = .zero, peakIdx = -1, peakCost: Decimal = .zero, peakReqs = 0
        for i in 0..<84 {
            let a0 = matrixCells[i * 2], a1 = matrixCells[i * 2 + 1], req = a0.requestCount + a1.requestCount, priced = a0.pricedRequestCount + a1.pricedRequestCount
            let tok = UsageTokenLimits.saturatingAdd(a0.totalTokens, a1.totalTokens); var cs = a0.totalCostUSD; cs.add(a1.totalCostUSD); let cDec = priced > 0 ? cs.toDecimal() : .zero
            pairReqs[i] = req; pairPriced[i] = priced; pairUnpriced[i] = a0.unpricedRequestCount + a1.unpricedRequestCount; pairTokens[i] = tok; pairCosts[i] = cDec
            if req > 0 { if priced > 0 && cDec > maxCost { maxCost = cDec }; if tok > maxTok || (tok == maxTok && peakIdx >= 0 && (cDec > peakCost || (cDec == peakCost && req > peakReqs))) { maxTok = tok; peakIdx = i; peakCost = cDec; peakReqs = req } }
        }
        var pairCells: [UsageWeekdayHourPairCell] = []; pairCells.reserveCapacity(84)
        for i in 0..<84 {
            let req = pairReqs[i], priced = pairPriced[i], tok = pairTokens[i], cDec = pairCosts[i]
            pairCells.append(UsageWeekdayHourPairCell(weekdayIndex: i / 12, hourPairStart: (i % 12) * 2, requestCount: req, pricedRequestCount: priced, unpricedRequestCount: pairUnpriced[i], totalTokens: tok, estimatedCostUSD: cDec, state: req > 0 ? .active(intensityBucket: max(1, intensityBucket(tokens: tok, maxTokens: maxTok))) : .empty, costIntensityBucket: req > 0 ? costIntensityBucket(costUSD: cDec, maxCostUSD: maxCost, pricedCount: priced) : 0, inSelectedWindow: true))
        }
        return BaseWeekdayHourPairs(cells: pairCells, peakPairID: peakIdx >= 0 ? pairCells[peakIdx].id : nil, maxPairTokens: maxTok, maxPairCostUSD: maxCost)
    }
    private static func maskedPairCells(from baseCells: [UsageWeekdayHourPairCell], windowBounds: WindowBoundsInfo) -> [UsageWeekdayHourPairCell] {
        guard windowBounds.restrictHours else { return baseCells }; var mLo: UInt64 = 0, mHi: UInt32 = 0
        if let sH = windowBounds.startHourTotal, let eH = windowBounds.endHourTotalInclusive, sH <= eH {
            for h in sH...min(eH, sH + 167) { let dc = floorDiv(h, 24), bit = weekdayMon0FromUnixDays(dc) * 12 + Int(h - dc * 24) / 2; if bit < 64 { mLo |= (UInt64(1) &<< bit) } else { mHi |= (UInt32(1) &<< (bit - 64)) } }
        }
        var updated = baseCells; for i in 0..<84 { let flag = i < 64 ? (mLo & (UInt64(1) &<< i)) != 0 : (mHi & (UInt32(1) &<< (i - 64))) != 0; if updated[i].inSelectedWindow != flag { updated[i] = updated[i].withInSelectedWindow(flag) } }
        return updated
    }
    internal static func resliceHistoricalRhythm(reusing previous: UsageHistoricalRhythmSnapshot, catalogs: SlotCatalogs, cutoffDate: Date?, now: Date) -> UsageHistoricalRhythmSnapshot {
        let (todayCivil, todayDayID) = todayCivilComponents(for: now, calendar: catalogs.calendar), bounds = WindowBoundsInfo.from(cutoffDate: cutoffDate, now: now, calendar: catalogs.calendar)
        let calStartCivil = (todayCivil - Int64(weekdayMon0FromUnixDays(todayCivil))) - Int64((UsageHistoricalRhythmSnapshot.calendarWeekCount - 1) * 7), tz = catalogs.calendar.timeZone
        let expStart = localMidnightDate(forCivilDay: calStartCivil, timeZone: tz, fixedOffsetSeconds: fixedOffsetIfKnownUTC(tz, referenceNow: now, approxAfter: Date(timeIntervalSince1970: Double(calStartCivil) * 86_400.0)))
        if previous.referenceDayID == todayDayID, previous.timestampedTurnCount == catalogs.allHistoryTimestampedTurnCount, previous.weekdayHourPairs.count == UsageHistoricalRhythmSnapshot.pairMatrixCellCount, previous.calendar12Weeks.count == UsageHistoricalRhythmSnapshot.calendarCellCount, previous.calendar12Weeks.first?.dayStart == expStart {
            let pairCells = maskedPairCells(from: catalogs.baseWeekdayHourPairs.cells, windowBounds: bounds); var calCells = previous.calendar12Weeks
            for off in 0..<UsageHistoricalRhythmSnapshot.calendarCellCount { let cc = calStartCivil + Int64(off), inWin = cc <= todayCivil && (bounds.startCivil.map { cc >= $0 } ?? true) && (bounds.endCivilInclusive.map { cc <= $0 } ?? true); if calCells[off].inSelectedWindow != inWin { calCells[off] = calCells[off].withInSelectedWindow(inWin) } }
            return UsageHistoricalRhythmSnapshot(weekdayHourPairs: pairCells, calendar12Weeks: calCells, activeDayCount12Weeks: previous.activeDayCount12Weeks, currentStreakDays: previous.currentStreakDays, longestStreakDays: previous.longestStreakDays, peakDayID12Weeks: previous.peakDayID12Weeks, maxDayTokens12Weeks: previous.maxDayTokens12Weeks, maxDayCostUSD12Weeks: previous.maxDayCostUSD12Weeks, peakPairID: previous.peakPairID, maxPairTokens: previous.maxPairTokens, maxPairCostUSD: previous.maxPairCostUSD, timestampedTurnCount: previous.timestampedTurnCount, referenceDayID: previous.referenceDayID)
        }
        return buildHistoricalRhythm(matrixCells: catalogs.allHistoryMatrixCells, days: catalogs.allHistoryDays, timestampedTurnCount: catalogs.allHistoryTimestampedTurnCount, windowBounds: bounds, basePairs: catalogs.baseWeekdayHourPairs, referenceNow: now, calendar: catalogs.calendar)
    }
    internal static func buildHistoricalRhythm(matrixCells: [MatrixCellAccumulator], days: [HistoricalDayRecord], timestampedTurnCount: Int, windowBounds: WindowBoundsInfo, basePairs: BaseWeekdayHourPairs? = nil, referenceNow: Date, calendar: Calendar) -> UsageHistoricalRhythmSnapshot {
        let base = basePairs ?? buildBaseWeekdayHourPairs(matrixCells: matrixCells), pairCells = maskedPairCells(from: base.cells, windowBounds: windowBounds)
        let g = buildCalendarGrid(weekCount: UsageHistoricalRhythmSnapshot.calendarWeekCount, sources: daySources(from: days), cutoffCivil: windowBounds.startCivil, endCivilInclusive: windowBounds.endCivilInclusive, markOutOfWindowAsOutsideState: false, previousCells: nil, previousRefDayID: nil, referenceNow: referenceNow, calendar: calendar)
        return UsageHistoricalRhythmSnapshot(weekdayHourPairs: pairCells, calendar12Weeks: g.cells, activeDayCount12Weeks: g.activeDayCount, currentStreakDays: g.currentStreakDays, longestStreakDays: g.longestStreakDays, peakDayID12Weeks: g.peakDayID, maxDayTokens12Weeks: g.maxDayTokens, maxDayCostUSD12Weeks: g.maxDayCostUSD, peakPairID: base.peakPairID, maxPairTokens: base.maxPairTokens, maxPairCostUSD: base.maxPairCostUSD, timestampedTurnCount: timestampedTurnCount, referenceDayID: g.todayDayID)
    }

    internal static func computeRolling5hBurnRate(now: Date, epochHours: [EpochHourRecord]) -> UsageBurnRateState {
        computeRolling5hBurnRateWithDetail(now: now, epochHours: epochHours).state
    }

    internal static func computeRolling5hBurnRateWithDetail(now: Date, epochHours: [EpochHourRecord]) -> (state: UsageBurnRateState, detail: UsageBurnRateDetail) {
        guard !epochHours.isEmpty else { return (.unavailable, .unavailable) }
        let nowHour = epochHourIndex(for: now), curStart = nowHour - 4
        var hasNonFuture = false, winReqs = 0, winPriced = 0, winUnpriced = 0, winTokens: Int64 = 0, winCost = FastDecimalSum()
        let estB = max(1, epochHours.count / 5 + 1)
        var histTok: [Int64] = []; histTok.reserveCapacity(estB)
        var histCost: [Double] = []; histCost.reserveCapacity(estB)
        var actID = Int64.min, actTok: Int64 = 0, actPriced = 0, actUnpriced = 0, actCost = FastDecimalSum(), hasAct = false
        @inline(__always) func flushBlock() {
            guard hasAct else { return }
            if actTok > 0 { histTok.append(actTok) }
            if actPriced > 0 && actUnpriced == 0 { let d = actCost.toDoubleFast(); if d.isFinite && d >= 0 { histCost.append(d) } }
        }
        for rec in epochHours {
            let h = rec.hourEpochIndex; guard h <= nowHour else { continue }; hasNonFuture = true
            if h >= curStart {
                winReqs += rec.requestCount; winPriced += rec.pricedRequestCount; winUnpriced += rec.unpricedRequestCount
                winTokens = UsageTokenLimits.saturatingAdd(winTokens, rec.totalTokens); winCost.add(rec.totalCostUSD)
            } else {
                let bid = floorDiv(h - curStart, 5)
                if hasAct && bid == actID {
                    actTok = UsageTokenLimits.saturatingAdd(actTok, rec.totalTokens); actPriced += rec.pricedRequestCount; actUnpriced += rec.unpricedRequestCount; actCost.add(rec.totalCostUSD)
                } else {
                    flushBlock(); actID = bid; actTok = rec.totalTokens; actPriced = rec.pricedRequestCount; actUnpriced = rec.unpricedRequestCount; actCost = rec.totalCostUSD; hasAct = true
                }
            }
        }
        flushBlock()
        guard hasNonFuture else { return (.unavailable, .unavailable) }

        let histCount = histTok.count
        var histP90: Int64? = nil, histPeak: Int64? = nil
        if histCount >= UsageDiagnosticThresholds.minHistoricalBlocksForP90 {
            histTok.sort(); histPeak = histTok[histCount - 1]
            let pos = 0.90 * Double(histCount - 1), lo = Int(pos.rounded(.down)), hi = Int(pos.rounded(.up))
            if lo == hi { histP90 = histTok[lo] }
            else {
                let loV = Double(histTok[lo]), hiV = Double(histTok[hi]), interp = loV + (hiV - loV) * (pos - Double(lo))
                histP90 = interp >= Double(Int64.max) ? Int64.max : max(1, Int64(interp.rounded()))
            }
        }
        let fullyPriced = histCost.count
        var p90CostUSD: Double? = nil, peakCostUSD: Double? = nil
        if fullyPriced >= UsageDiagnosticThresholds.minHistoricalBlocksForP90 {
            histCost.sort(); peakCostUSD = histCost[fullyPriced - 1]; p90CostUSD = percentile(histCost, q: 0.90)
        }
        guard winReqs > 0, winTokens > 0 else {
            return (.quiet(historicalP90Tokens: histP90, historicalWindowCount: histCount), UsageBurnRateDetail(historicalFullyPricedWindowCount: fullyPriced, p90CostUSD: p90CostUSD, peakCostUSD: peakCostUSD))
        }
        let winCostDec = winCost.toDecimal()
        var cX2 = winCostDec * Decimal(2), costPerHr = Decimal()
        NSDecimalMultiplyByPowerOf10(&costPerHr, &cX2, -1, .bankers)
        let baseline: UsageBurnRateBaseline = if let p90 = histP90, let peak = histPeak, p90 > 0 {
            { let r = Double(winTokens) / Double(p90); return .calibrated(p90Tokens: p90, peakTokens: peak, ratioToP90: r, paceTier: r < 0.75 ? .calm : (r <= 1.15 ? .elevated : .surge)) }()
        } else {
            .insufficientHistory(observedWindows: histCount)
        }
        var ratioCost: Double? = nil, isAboveP90 = false
        if winUnpriced == 0, winPriced > 0, let p90C = p90CostUSD, p90C > 0 {
            let curD = decimalToDouble(winCostDec), r = curD / p90C
            ratioCost = r.isFinite ? r : nil; isAboveP90 = curD > p90C
        }
        return (
            .active(windowTokens: winTokens, windowCostUSD: winCostDec, requestCount: winReqs, tokensPerHour: winTokens / 5, costPerHourUSD: costPerHr, baseline: baseline),
            UsageBurnRateDetail(pricedRequestCount: winPriced, unpricedRequestCount: winUnpriced, windowCostUSD: winPriced > 0 ? winCostDec : nil, costPerHourUSD: winPriced > 0 ? costPerHr : nil, historicalFullyPricedWindowCount: fullyPriced, p90CostUSD: p90CostUSD, peakCostUSD: peakCostUSD, ratioToP90Cost: ratioCost, isAboveP90Cost: isAboveP90)
        )
    }
}

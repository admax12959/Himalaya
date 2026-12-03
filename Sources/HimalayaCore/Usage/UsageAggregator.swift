public import Foundation

/// Exact prefix record counts for all four `UsageTimeRange` windows in a `UsagePreparedIndex`.
/// Enables O(log N) boundary-change detection so time-range caches stay valid indefinitely until
/// a real turn actually ages across a 24H / 7D / 30D cutoff.
public struct UsageTimeRangeWindowCounts: Sendable, Equatable, Hashable {
    public let day24h: Int
    public let days7: Int
    public let days30: Int
    public let all: Int

    public init(day24h: Int, days7: Int, days30: Int, all: Int) {
        self.day24h = day24h
        self.days7 = days7
        self.days30 = days30
        self.all = all
    }

    public subscript(_ timeRange: UsageTimeRange) -> Int {
        switch timeRange {
        case .day24h: return day24h
        case .days7: return days7
        case .days30: return days30
        case .all: return all
        }
    }
}

/// Precomputed snapshots across all four `UsageTimeRange` windows anchored to a single `referenceDate`.
/// Enables O(1) instant switching between `24H`, `7D`, `30D`, and `All` without re-aggregating raw turns.
public struct UsageTimeRangeSnapshotBundle: Sendable, Equatable {
    public let referenceDate: Date
    public let day24h: UsageAggregateSnapshot
    public let days7: UsageAggregateSnapshot
    public let days30: UsageAggregateSnapshot
    public let all: UsageAggregateSnapshot
    public let windowCounts: UsageTimeRangeWindowCounts

    public init(
        referenceDate: Date,
        day24h: UsageAggregateSnapshot,
        days7: UsageAggregateSnapshot,
        days30: UsageAggregateSnapshot,
        all: UsageAggregateSnapshot
    ) {
        self.referenceDate = referenceDate
        self.day24h = day24h
        self.days7 = days7
        self.days30 = days30
        self.all = all
        self.windowCounts = UsageTimeRangeWindowCounts(
            day24h: day24h.requests.count,
            days7: days7.requests.count,
            days30: days30.requests.count,
            all: all.requests.count
        )
    }

    public subscript(_ timeRange: UsageTimeRange) -> UsageAggregateSnapshot {
        switch timeRange {
        case .day24h: return day24h
        case .days7: return days7
        case .days30: return days30
        case .all: return all
        }
    }
}

/// Immutable, pre-resolved usage telemetry index built once per `(turns, catalog, calendar)`.
///
/// Deduplicates turns, normalizes model IDs, resolves effective-date pricing, computes exact `Decimal` costs,
/// caches calendar day keys, and sorts records newest-first once — so time-range slicing and multi-window
/// aggregation run in a single linear pass with zero regex, zero pricing resolution, zero `Decimal` division,
/// and zero ICU calendar work.
public struct UsagePreparedIndex: Sendable {
    public let records: [UsageRequestRecord]
    public let recordIndexByKey: [TurnKey: Int]
    internal let metadata: [UsageAggregator.PreparedTurnMetadata]
    internal let preparedPricingByFamilyID: [String: PricingCatalog.PreparedModelPricing]

    internal init(
        records: [UsageRequestRecord],
        recordIndexByKey: [TurnKey: Int],
        metadata: [UsageAggregator.PreparedTurnMetadata],
        preparedPricingByFamilyID: [String: PricingCatalog.PreparedModelPricing] = [:]
    ) {
        self.records = records
        self.recordIndexByKey = recordIndexByKey
        self.metadata = metadata
        self.preparedPricingByFamilyID = preparedPricingByFamilyID
    }

    public var isEmpty: Bool {
        records.isEmpty
    }

    /// O(1) resolution of pre-compiled model pricing for a canonical family ID at `timestamp`,
    /// avoiding repeated model ID normalization and catalog lookups on `@MainActor`.
    public func resolvePricing(
        forFamilyID canonicalFamilyID: String,
        at timestamp: Date?
    ) -> ResolvedModelPricing? {
        preparedPricingByFamilyID[canonicalFamilyID]?.resolve(at: timestamp)
    }

    /// Returns the prefix length in `records` matching `timeRange` relative to `now` in O(log N).
    public func windowCount(for timeRange: UsageTimeRange, now: Date) -> Int {
        guard let cutoff = timeRange.cutoffDate(relativeTo: now) else {
            return records.count
        }
        return prefixCount(since: cutoff)
    }

    /// Returns the prefix length in `records` matching `preset` relative to `now` in O(log N).
    public func windowCount(
        for preset: UsageRangePreset,
        now: Date,
        calendar: Calendar = .current
    ) -> Int {
        guard let cutoff = preset.cutoffDate(relativeTo: now, calendar: calendar) else {
            return records.count
        }
        return prefixCount(since: cutoff)
    }

    private func prefixCount(since cutoff: Date) -> Int {
        // `records` is sorted by timestamp descending, with `nil` timestamps strictly at the end.
        var low = 0
        var high = records.count
        while low < high {
            let mid = low + (high - low) / 2
            if let ts = records[mid].timestamp, ts >= cutoff {
                low = mid + 1
            } else {
                high = mid
            }
        }
        return low
    }

    /// Aggregates a single CC Switch-aligned `UsageRangePreset` over the matching prefix `0..<windowCount`.
    public func aggregate(
        preset: UsageRangePreset,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> UsageAggregateSnapshot {
        let end = windowCount(for: preset, now: now, calendar: calendar)
        let mappedRange = preset.equivalentTimeRange
        guard end > 0 else {
            return UsageAggregateSnapshot.empty(timeRange: mappedRange, generatedAt: now)
        }
        var state = UsageAggregator.AggregationState(includeHourlyBuckets: preset.isHourlyChart)
        for i in 0..<end {
            state.append(record: records[i], meta: metadata[i])
        }
        let windowRequests = (end == records.count) ? records : Array(records[0..<end])
        return state.finalize(timeRange: mappedRange, now: now, requests: windowRequests)
    }

    /// Computes all four window prefix lengths (`24H`, `7D`, `30D`, `All`) in O(log N) binary searches.
    public func windowCounts(now: Date) -> UsageTimeRangeWindowCounts {
        UsageTimeRangeWindowCounts(
            day24h: windowCount(for: .day24h, now: now),
            days7: windowCount(for: .days7, now: now),
            days30: windowCount(for: .days30, now: now),
            all: records.count
        )
    }

    /// O(1) lookup of a request record belonging to the active prefix window (`0..<windowCount`).
    public func record(for key: TurnKey, inWindowCount windowCount: Int) -> UsageRequestRecord? {
        guard let idx = recordIndexByKey[key], idx < windowCount, idx < records.count else {
            return nil
        }
        return records[idx]
    }

    /// Aggregates a single `UsageTimeRange` over the matching prefix `0..<windowCount`.
    public func aggregate(
        timeRange: UsageTimeRange,
        now: Date = Date()
    ) -> UsageAggregateSnapshot {
        let end = windowCount(for: timeRange, now: now)
        guard end > 0 else {
            return UsageAggregateSnapshot.empty(timeRange: timeRange, generatedAt: now)
        }
        var state = UsageAggregator.AggregationState(includeHourlyBuckets: timeRange == .day24h)
        for i in 0..<end {
            state.append(record: records[i], meta: metadata[i])
        }
        let windowRequests = (end == records.count) ? records : Array(records[0..<end])
        return state.finalize(timeRange: timeRange, now: now, requests: windowRequests)
    }

    /// Aggregates all four `UsageTimeRange` windows (`24H`, `7D`, `30D`, `All`) in one single O(N) prefix pass.
    public func aggregateAllRanges(now: Date = Date()) -> UsageTimeRangeSnapshotBundle {
        let end24h = windowCount(for: .day24h, now: now)
        let end7d = windowCount(for: .days7, now: now)
        let end30d = windowCount(for: .days30, now: now)
        let endAll = records.count

        var state = UsageAggregator.AggregationState(includeHourlyBuckets: true)

        for i in 0..<end24h {
            state.append(record: records[i], meta: metadata[i])
        }
        let snap24h: UsageAggregateSnapshot = end24h == 0
            ? UsageAggregateSnapshot.empty(timeRange: .day24h, generatedAt: now)
            : state.finalize(
                timeRange: .day24h,
                now: now,
                requests: (end24h == endAll) ? records : Array(records[0..<end24h])
            )

        // Multi-day windows plot daily buckets; disable hourly accumulation beyond 24H to stay O(1) per day.
        state.stopCollectingHourlyBuckets()

        let snap7d: UsageAggregateSnapshot
        if end7d == end24h {
            snap7d = snap24h.withTimeRange(.days7, preserveHourlyBuckets: false)
        } else {
            for i in end24h..<end7d {
                state.append(record: records[i], meta: metadata[i])
            }
            snap7d = state.finalize(
                timeRange: .days7,
                now: now,
                requests: (end7d == endAll) ? records : Array(records[0..<end7d])
            )
        }

        let snap30d: UsageAggregateSnapshot
        if end30d == end7d {
            snap30d = snap7d.withTimeRange(.days30, preserveHourlyBuckets: false)
        } else {
            for i in end7d..<end30d {
                state.append(record: records[i], meta: metadata[i])
            }
            snap30d = state.finalize(
                timeRange: .days30,
                now: now,
                requests: (end30d == endAll) ? records : Array(records[0..<end30d])
            )
        }

        let snapAll: UsageAggregateSnapshot
        if endAll == end30d {
            snapAll = snap30d.withTimeRange(.all, preserveHourlyBuckets: false)
        } else {
            for i in end30d..<endAll {
                state.append(record: records[i], meta: metadata[i])
            }
            snapAll = state.finalize(
                timeRange: .all,
                now: now,
                requests: records
            )
        }

        return UsageTimeRangeSnapshotBundle(
            referenceDate: now,
            day24h: snap24h,
            days7: snap7d,
            days30: snap30d,
            all: snapAll
        )
    }

    /// Returns the exact number of prefix records that `resliceChangedRanges(from:now:upTo:)` needs to scan.
    /// Returns `0` when every range up to `maxRange` already matches `live`.
    public static func resliceWorkCount(
        from previous: UsageTimeRangeWindowCounts,
        to live: UsageTimeRangeWindowCounts,
        upTo maxRange: UsageTimeRange = .all
    ) -> Int {
        let need24h = live.day24h != previous.day24h
        let need7d = (maxRange != .day24h) && (live.days7 != previous.days7)
        let need30d = (maxRange == .days30 || maxRange == .all) && (live.days30 != previous.days30)
        let needAll = (maxRange == .all) && (live.all != previous.all)

        if needAll { return live.all }
        if need30d { return live.days30 }
        if need7d { return live.days7 }
        if need24h { return live.day24h }
        return 0
    }

    /// Incrementally reslices ONLY the ranges `<= maxRange` whose rolling-cutoff record prefix count changed
    /// relative to `previous`, reusing unchanged snapshots (including `.all` and larger windows) in O(1).
    ///
    /// Example: When turns age across the 24H cutoff and the user clicks `24H` (`maxRange == .day24h`),
    /// this scans ONLY `0..<end24h` instead of re-aggregating `7D`, `30D`, and `All`.
    public func resliceChangedRanges(
        from previous: UsageTimeRangeSnapshotBundle,
        now: Date = Date(),
        upTo maxRange: UsageTimeRange = .all
    ) -> UsageTimeRangeSnapshotBundle {
        let end24h = windowCount(for: .day24h, now: now)
        let end7d = (maxRange == .day24h) ? previous.windowCounts.days7 : windowCount(for: .days7, now: now)
        let end30d = (maxRange == .days30 || maxRange == .all) ? windowCount(for: .days30, now: now) : previous.windowCounts.days30
        let endAll = records.count

        let need24h = (end24h != previous.windowCounts.day24h)
        let need7d = (maxRange != .day24h) && (end7d != previous.windowCounts.days7)
        let need30d = (maxRange == .days30 || maxRange == .all) && (end30d != previous.windowCounts.days30)
        let needAll = (maxRange == .all) && (endAll != previous.windowCounts.all)

        guard need24h || need7d || need30d || needAll else {
            return previous
        }

        let maxEnd: Int
        if needAll {
            maxEnd = endAll
        } else if need30d {
            maxEnd = end30d
        } else if need7d {
            maxEnd = end7d
        } else {
            maxEnd = end24h
        }

        var state = UsageAggregator.AggregationState(includeHourlyBuckets: need24h)
        var cursor = 0

        let snap24h: UsageAggregateSnapshot
        if need24h {
            let target = min(end24h, maxEnd)
            while cursor < target {
                state.append(record: records[cursor], meta: metadata[cursor])
                cursor += 1
            }
            snap24h = end24h == 0
                ? UsageAggregateSnapshot.empty(timeRange: .day24h, generatedAt: now)
                : state.finalize(
                    timeRange: .day24h,
                    now: now,
                    requests: (end24h == endAll) ? records : Array(records[0..<end24h])
                )
        } else {
            snap24h = previous.day24h
        }

        state.stopCollectingHourlyBuckets()

        let snap7d: UsageAggregateSnapshot
        if need7d {
            if end7d == 0 {
                snap7d = UsageAggregateSnapshot.empty(timeRange: .days7, generatedAt: now)
            } else if need24h && end7d == end24h {
                snap7d = snap24h.withTimeRange(.days7, preserveHourlyBuckets: false)
            } else {
                let target = min(end7d, maxEnd)
                while cursor < target {
                    state.append(record: records[cursor], meta: metadata[cursor])
                    cursor += 1
                }
                snap7d = state.finalize(
                    timeRange: .days7,
                    now: now,
                    requests: (end7d == endAll) ? records : Array(records[0..<end7d])
                )
            }
        } else {
            snap7d = previous.days7
        }

        let snap30d: UsageAggregateSnapshot
        if need30d {
            if end30d == 0 {
                snap30d = UsageAggregateSnapshot.empty(timeRange: .days30, generatedAt: now)
            } else if need7d && end30d == end7d {
                snap30d = snap7d.withTimeRange(.days30, preserveHourlyBuckets: false)
            } else {
                let target = min(end30d, maxEnd)
                while cursor < target {
                    state.append(record: records[cursor], meta: metadata[cursor])
                    cursor += 1
                }
                snap30d = state.finalize(
                    timeRange: .days30,
                    now: now,
                    requests: (end30d == endAll) ? records : Array(records[0..<end30d])
                )
            }
        } else {
            snap30d = previous.days30
        }

        let snapAll: UsageAggregateSnapshot
        if needAll {
            if endAll == 0 {
                snapAll = UsageAggregateSnapshot.empty(timeRange: .all, generatedAt: now)
            } else if need30d && endAll == end30d {
                snapAll = snap30d.withTimeRange(.all, preserveHourlyBuckets: false)
            } else {
                while cursor < endAll {
                    state.append(record: records[cursor], meta: metadata[cursor])
                    cursor += 1
                }
                snapAll = state.finalize(
                    timeRange: .all,
                    now: now,
                    requests: records
                )
            }
        } else {
            snapAll = previous.all
        }

        return UsageTimeRangeSnapshotBundle(
            referenceDate: now,
            day24h: snap24h,
            days7: snap7d,
            days30: snap30d,
            all: snapAll
        )
    }
}

private extension UsageAggregateSnapshot {
    func withTimeRange(
        _ nextRange: UsageTimeRange,
        preserveHourlyBuckets: Bool = true
    ) -> UsageAggregateSnapshot {
        UsageAggregateSnapshot(
            timeRange: nextRange,
            generatedAt: generatedAt,
            totalRequests: totalRequests,
            pricedRequests: pricedRequests,
            unpricedRequests: unpricedRequests,
            totalInputTokens: totalInputTokens,
            totalOutputTokens: totalOutputTokens,
            totalThinkingTokens: totalThinkingTokens,
            totalCacheReadTokens: totalCacheReadTokens,
            totalCacheWrite5mTokens: totalCacheWrite5mTokens,
            totalCacheWrite1hTokens: totalCacheWrite1hTokens,
            overallCacheHitRate: overallCacheHitRate,
            weightedDecodeTokensPerSecond: weightedDecodeTokensPerSecond,
            weightedE2ETokensPerSecond: weightedE2ETokensPerSecond,
            weightedEstimatedTokensPerSecond: weightedEstimatedTokensPerSecond,
            medianTTFTMs: medianTTFTMs,
            totalCostUSD: totalCostUSD,
            models: models,
            dailyBuckets: dailyBuckets,
            hourlyBuckets: preserveHourlyBuckets ? hourlyBuckets : [],
            requests: requests
        )
    }
}

/// Pure, deterministic in-memory aggregator computing Antigravity token totals, cache hit rates,
/// weighted decode/E2E/estimated throughput, exact median TTFT, hourly & daily buckets, and exact `Decimal` USD costs.
public enum UsageAggregator {
    /// Default prompt token threshold for tiered long-context pricing when a model omits `contextThresholdTokens`.
    public static let defaultContextThresholdTokens: Int64 = 200_000

    /// Minimum output tokens required for a native-timing step to qualify for decode speed aggregation.
    public static let minimumSpeedOutputTokens: Int64 = 32

    /// Minimum pure streaming duration (ms) required for a native-timing step to qualify for decode speed.
    public static let minimumSpeedStreamingMs: Int64 = 400

    /// Upper plausibility bound (tok/s) rejecting gRPC trailing-buffer flush spikes.
    public static let maximumPlausibleStepTokensPerSecond: Double = 2_500.0

    /// CC Switch-aligned session estimated speed thresholds (`SPEED_ESTIMATE_MIN_OUTPUT_TOKENS`,
    /// `SPEED_ESTIMATE_MIN_DURATION_MS`, `SPEED_MAX_TPS`).
    public static let estimatedSpeedMinOutputTokens: Int64 = 200
    public static let estimatedSpeedMinDurationMs: Int64 = 1_000
    public static let estimatedSpeedMaxTPS: Double = 10_000.0

    /// Fallback multiplier for 1-hour cache writes relative to 5-minute cache writes (`1.6x`).
    public static let cacheWrite1hFallbackMultiplier: Decimal = Decimal(string: "1.6", locale: Locale(identifier: "en_US_POSIX"))!

    /// Computes exact per-turn USD cost breakdown using `Decimal` arithmetic.
    ///
    /// Rules:
    /// - Evaluates long-context tiered pricing strictly per request (`turn.totalPromptTokens > threshold`).
    /// - Falls back proportionally (`baseCacheRead * (inputAbove / baseInput)`) if `cacheReadAboveThreshold` is absent.
    /// - Falls back to `1.6x` of 5m cache write rate if `cacheWrite1h` rate is absent.
    /// - `turn.outputTokens` ALREADY includes `thinkingTokens`; `thinkingTokens` is NEVER billed separately.
    public static func costForTurn(
        _ turn: RawUsageTurn,
        catalog: PricingCatalog
    ) -> TurnCostBreakdown {
        guard let pricing = catalog.resolvePricing(
            for: turn.rawModelID,
            displayLabel: turn.displayLabel,
            at: turn.timestamp
        ) else {
            return .unpriced
        }
        return costForTurn(turn, resolvedPricing: pricing)
    }

    /// Computes exact per-turn USD cost breakdown from a pre-resolved `ResolvedModelPricing`.
    public static func costForTurn(
        _ turn: RawUsageTurn,
        resolvedPricing pricing: ResolvedModelPricing
    ) -> TurnCostBreakdown {
        let outcome = PricingCatalog.PreparedPricingOutcome(resolved: pricing)
        return costForTurn(
            input: UsageTokenLimits.clampField(turn.inputTokens),
            output: UsageTokenLimits.clampField(turn.outputTokens),
            cacheRead: UsageTokenLimits.clampField(turn.cacheReadTokens),
            cacheWrite5m: UsageTokenLimits.clampField(turn.cacheWriteTokens),
            cacheWrite1h: UsageTokenLimits.clampField(turn.cacheWrite1hTokens),
            totalPrompt: turn.totalPromptTokens,
            preparedOutcome: outcome
        )
    }

    private static func costForTurn(
        input: Int64,
        output: Int64,
        cacheRead: Int64,
        cacheWrite5m: Int64,
        cacheWrite1h: Int64,
        totalPrompt: Int64,
        preparedOutcome outcome: PricingCatalog.PreparedPricingOutcome
    ) -> TurnCostBreakdown {
        let useAbove: Bool
        let rates: PricingCatalog.EffectiveTierRates
        if let aboveRates = outcome.aboveEffectiveRates, totalPrompt > outcome.contextThresholdTokens {
            useAbove = true
            rates = aboveRates
        } else {
            useAbove = false
            rates = outcome.baseEffectiveRates
        }

        let inputUSD = tokenCostUSD(tokens: input, ratePerMillion: rates.inputRate)
        let outputUSD = tokenCostUSD(tokens: output, ratePerMillion: rates.outputRate)
        let cacheReadUSD = tokenCostUSD(tokens: cacheRead, ratePerMillion: rates.cacheReadRate)
        let cacheWrite5mUSD = tokenCostUSD(tokens: cacheWrite5m, ratePerMillion: rates.cacheWrite5mRate)
        let cacheWrite1hUSD = tokenCostUSD(tokens: cacheWrite1h, ratePerMillion: rates.cacheWrite1hRate)
        var totalUSD = inputUSD
        if outputUSD != .zero { totalUSD += outputUSD }
        if cacheReadUSD != .zero { totalUSD += cacheReadUSD }
        if cacheWrite5mUSD != .zero { totalUSD += cacheWrite5mUSD }
        if cacheWrite1hUSD != .zero { totalUSD += cacheWrite1hUSD }

        return TurnCostBreakdown(
            totalUSD: totalUSD,
            inputUSD: inputUSD,
            outputUSD: outputUSD,
            cacheReadUSD: cacheReadUSD,
            cacheWrite5mUSD: cacheWrite5mUSD,
            cacheWrite1hUSD: cacheWrite1hUSD,
            usedAboveThresholdRates: useAbove,
            provenance: outcome.resolved.provenance
        )
    }

    @inline(__always)
    private static func tokenCostUSD(tokens: Int64, ratePerMillion: Decimal) -> Decimal {
        guard tokens > 0, ratePerMillion > .zero else {
            return .zero
        }
        var product = Decimal(tokens) * ratePerMillion
        var scaled = Decimal()
        NSDecimalMultiplyByPowerOf10(&scaled, &product, -6, .bankers)
        return scaled
    }

    /// Deduplicates raw turns by `TurnKey`, preferring Path A (SQLite Protobuf) over Path B (JSONL).
    public static func deduplicateTurns(_ turns: [RawUsageTurn]) -> [RawUsageTurn] {
        var byKey: [TurnKey: RawUsageTurn] = [:]
        byKey.reserveCapacity(turns.count)

        for turn in turns {
            let key = turn.turnKey
            if let existing = byKey[key] {
                if shouldPrefer(turn, over: existing) {
                    byKey[key] = turn
                }
            } else {
                byKey[key] = turn
            }
        }

        return byKey.keys.sorted().compactMap { byKey[$0] }
    }

    /// Builds a reusable `UsagePreparedIndex` for fast O(1)/O(N) multi-range aggregation and request lookup.
    public static func prepareIndex(
        turns: [RawUsageTurn],
        catalog: PricingCatalog,
        calendar: Calendar = .current,
        assumeDeduplicated: Bool = false
    ) -> UsagePreparedIndex {
        let (pairs, sortedOrder, pricingByFamily) = buildPreparedPairsAndOrder(
            turns: turns,
            catalog: catalog,
            cutoff: nil,
            calendar: calendar,
            assumeDeduplicated: assumeDeduplicated
        )

        var records: [UsageRequestRecord] = []
        var metadata: [PreparedTurnMetadata] = []
        var indexByKey: [TurnKey: Int] = [:]
        records.reserveCapacity(sortedOrder.count)
        metadata.reserveCapacity(sortedOrder.count)
        indexByKey.reserveCapacity(sortedOrder.count)

        for (outIdx, key) in sortedOrder.enumerated() {
            let item = pairs[key.index]
            records.append(item.record)
            metadata.append(item.meta)
            indexByKey[item.record.turnKey] = outIdx
        }

        return UsagePreparedIndex(
            records: records,
            recordIndexByKey: indexByKey,
            metadata: metadata,
            preparedPricingByFamilyID: pricingByFamily
        )
    }

    /// Aggregates raw usage turns against the active `PricingCatalog` and `UsageTimeRange`.
    /// Pure, side-effect-free, and permutation-invariant.
    public static func aggregate(
        turns: [RawUsageTurn],
        catalog: PricingCatalog,
        timeRange: UsageTimeRange,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> UsageAggregateSnapshot {
        let cutoff = timeRange.cutoffDate(relativeTo: now)
        let (pairs, sortedOrder, _) = buildPreparedPairsAndOrder(
            turns: turns,
            catalog: catalog,
            cutoff: cutoff,
            calendar: calendar,
            assumeDeduplicated: false
        )

        guard !sortedOrder.isEmpty else {
            return UsageAggregateSnapshot.empty(timeRange: timeRange, generatedAt: now)
        }

        var state = AggregationState(includeHourlyBuckets: timeRange == .day24h)
        var requestRecords: [UsageRequestRecord] = []
        requestRecords.reserveCapacity(sortedOrder.count)

        for key in sortedOrder {
            let item = pairs[key.index]
            state.append(record: item.record, meta: item.meta)
            requestRecords.append(item.record)
        }

        return state.finalize(timeRange: timeRange, now: now, requests: requestRecords)
    }

    private struct PreparedRecordPair {
        let record: UsageRequestRecord
        let meta: PreparedTurnMetadata
    }

    private struct TimeIndexSortKey {
        let timestamp: Double
        let index: Int
        let hasTimestamp: Bool
    }

    private static func buildPreparedPairsAndOrder(
        turns: [RawUsageTurn],
        catalog: PricingCatalog,
        cutoff: Date?,
        calendar: Calendar,
        assumeDeduplicated: Bool
    ) -> (pairs: [PreparedRecordPair], order: [TimeIndexSortKey], pricingByFamily: [String: PricingCatalog.PreparedModelPricing]) {
        guard !turns.isEmpty else { return ([], [], [:]) }

        var modelCache: [ModelLookupCacheKey: CachedModelResolution] = [:]
        var dayKeyCache = DayKeyCache(calendar: calendar)
        var pairs: [PreparedRecordPair] = []
        var order: [TimeIndexSortKey] = []

        if assumeDeduplicated {
            pairs.reserveCapacity(turns.count)
            order.reserveCapacity(turns.count)
            for turn in turns {
                if let pair = prepareTurn(
                    turn,
                    cutoff: cutoff,
                    catalog: catalog,
                    modelCache: &modelCache,
                    dayKeyCache: &dayKeyCache
                ) {
                    let idx = pairs.count
                    pairs.append(pair)
                    if let ts = pair.record.timestamp {
                        order.append(TimeIndexSortKey(timestamp: ts.timeIntervalSinceReferenceDate, index: idx, hasTimestamp: true))
                    } else {
                        order.append(TimeIndexSortKey(timestamp: 0, index: idx, hasTimestamp: false))
                    }
                }
            }
        } else {
            var byKey: [TurnKey: RawUsageTurn] = [:]
            byKey.reserveCapacity(turns.count)
            for turn in turns {
                let key = turn.turnKey
                if let existing = byKey[key] {
                    if shouldPrefer(turn, over: existing) {
                        byKey[key] = turn
                    }
                } else {
                    byKey[key] = turn
                }
            }
            pairs.reserveCapacity(byKey.count)
            order.reserveCapacity(byKey.count)
            for turn in byKey.values {
                if let pair = prepareTurn(
                    turn,
                    cutoff: cutoff,
                    catalog: catalog,
                    modelCache: &modelCache,
                    dayKeyCache: &dayKeyCache
                ) {
                    let idx = pairs.count
                    pairs.append(pair)
                    if let ts = pair.record.timestamp {
                        order.append(TimeIndexSortKey(timestamp: ts.timeIntervalSinceReferenceDate, index: idx, hasTimestamp: true))
                    } else {
                        order.append(TimeIndexSortKey(timestamp: 0, index: idx, hasTimestamp: false))
                    }
                }
            }
        }

        // Sort lightweight 24-byte zero-ARC index keys instead of swapping ~500-byte structs.
        order.sort { lhs, rhs in
            if lhs.hasTimestamp != rhs.hasTimestamp {
                return lhs.hasTimestamp
            }
            if lhs.hasTimestamp && lhs.timestamp != rhs.timestamp {
                return lhs.timestamp > rhs.timestamp
            }
            return pairs[lhs.index].record.turnKey > pairs[rhs.index].record.turnKey
        }

        var pricingByFamily: [String: PricingCatalog.PreparedModelPricing] = [:]
        pricingByFamily.reserveCapacity(modelCache.count)
        for resolution in modelCache.values {
            if let prepared = resolution.preparedPricing {
                pricingByFamily[resolution.normalized.canonicalFamilyID] = prepared
            }
        }

        return (pairs, order, pricingByFamily)
    }

    private static func prepareTurn(
        _ turn: RawUsageTurn,
        cutoff: Date?,
        catalog: PricingCatalog,
        modelCache: inout [ModelLookupCacheKey: CachedModelResolution],
        dayKeyCache: inout DayKeyCache
    ) -> PreparedRecordPair? {
        if turn.isEmptyUsage {
            return nil
        }

        if let cutoff {
            guard let ts = turn.timestamp, ts >= cutoff else {
                return nil
            }
        }

        let cacheKey = ModelLookupCacheKey(rawModelID: turn.rawModelID, displayLabel: turn.displayLabel)
        let resolution: CachedModelResolution
        if let existing = modelCache[cacheKey] {
            resolution = existing
        } else {
            let normalized = ModelIDNormalizer.normalize(
                rawModelID: turn.rawModelID,
                displayLabel: turn.displayLabel
            )
            let prepared = catalog.preparePricing(for: normalized)
            let trimmedDisplayLabel = turn.displayLabel?.trimmingCharacters(in: .whitespacesAndNewlines)
            let nativeFallbackDisplay = (trimmedDisplayLabel?.isEmpty == false) ? trimmedDisplayLabel : nil
            let defaultDisplay = normalized.canonicalDisplayName
                ?? nativeFallbackDisplay
                ?? ModelIDNormalizer.displayName(for: normalized.canonicalFamilyID)
            let displayModelID = resolveDisplayModelID(
                rawModelID: turn.rawModelID,
                displayLabel: turn.displayLabel,
                canonicalFamilyID: normalized.canonicalFamilyID
            )
            let supportsCaching = ModelIDNormalizer.supportsContextCaching(canonicalFamilyID: normalized.canonicalFamilyID)
            let created = CachedModelResolution(
                normalized: normalized,
                preparedPricing: prepared,
                defaultDisplayName: defaultDisplay,
                displayModelID: displayModelID,
                supportsCaching: supportsCaching
            )
            modelCache[cacheKey] = created
            resolution = created
        }

        let normalized = resolution.normalized
        let familyID = normalized.canonicalFamilyID

        let input = UsageTokenLimits.clampField(turn.inputTokens)
        let output = UsageTokenLimits.clampField(turn.outputTokens)
        let thinkingClamped = turn.thinkingTokens.map { UsageTokenLimits.clampField($0) }
        let cacheRead = UsageTokenLimits.clampField(turn.cacheReadTokens)
        let cacheWrite5m = UsageTokenLimits.clampField(turn.cacheWriteTokens)
        let cacheWrite1h = UsageTokenLimits.clampField(turn.cacheWrite1hTokens)
        let turnCacheWrite = UsageTokenLimits.saturatingAdd(cacheWrite5m, cacheWrite1h)
        let turnPromptA = UsageTokenLimits.saturatingAdd(input, cacheRead)
        let turnPrompt = UsageTokenLimits.saturatingAdd(turnPromptA, turnCacheWrite)
        let turnTotal = UsageTokenLimits.saturatingAdd(turnPrompt, output)

        let pricingOutcome = resolution.preparedPricing?.resolveOutcome(at: turn.timestamp)
        let resolvedPricing = pricingOutcome?.resolved
        let costBreakdown: TurnCostBreakdown = {
            if let pricingOutcome {
                return costForTurn(
                    input: input,
                    output: output,
                    cacheRead: cacheRead,
                    cacheWrite5m: cacheWrite5m,
                    cacheWrite1h: cacheWrite1h,
                    totalPrompt: turnPrompt,
                    preparedOutcome: pricingOutcome
                )
            }
            return .unpriced
        }()

        let validTTFTMs: Int64? = {
            guard turn.hasNativeTiming,
                  let ttft = turn.ttftMs,
                  ttft >= 0 else {
                return nil
            }
            return ttft
        }()

        let validStreamingMs: Int64? = {
            guard turn.hasNativeTiming,
                  let streamingMs = turn.streamingMs,
                  streamingMs >= 0 else {
                return nil
            }
            return streamingMs
        }()

        let qualifiedStreamingMs: Int64?
        let stepDecodeTPS: Double?
        let speedExclusion: UsageSpeedExclusionReason?

        if !turn.hasNativeTiming {
            qualifiedStreamingMs = nil
            stepDecodeTPS = nil
            speedExclusion = .noNativeTiming
        } else if output < minimumSpeedOutputTokens {
            qualifiedStreamingMs = nil
            stepDecodeTPS = nil
            speedExclusion = .tooFewOutputTokens
        } else if let streamingMs = validStreamingMs, streamingMs >= minimumSpeedStreamingMs {
            let candidateTPS = Double(output) / (Double(streamingMs) / 1_000.0)
            if candidateTPS <= maximumPlausibleStepTokensPerSecond {
                qualifiedStreamingMs = streamingMs
                stepDecodeTPS = candidateTPS
                speedExclusion = nil
            } else {
                qualifiedStreamingMs = nil
                stepDecodeTPS = nil
                speedExclusion = .implausibleBurstSpike
            }
        } else {
            qualifiedStreamingMs = nil
            stepDecodeTPS = nil
            speedExclusion = .tooShortStreamingDuration
        }

        let stepTotalDurationMs: Int64? = {
            if let ttft = validTTFTMs, let streaming = validStreamingMs {
                return UsageTokenLimits.saturatingAdd(ttft, streaming)
            }
            return nil
        }()

        let stepE2ETPS: Double? = {
            guard let streamingMs = qualifiedStreamingMs,
                  let ttft = validTTFTMs else {
                return nil
            }
            let e2eMs = UsageTokenLimits.saturatingAdd(ttft, streamingMs)
            guard e2eMs > 0 else { return nil }
            return Double(output) / (Double(e2eMs) / 1_000.0)
        }()

        // CC Switch-aligned session estimated speed: output_tokens / (total_duration_ms / 1000.0),
        // requiring output >= 200, total_duration_ms >= 1000ms, and <= 10,000 tok/s.
        let qualifiedEstimatedDurationMs: Int64?
        let stepEstimatedTPS: Double?
        let estSpeedExclusion: UsageSpeedExclusionReason?
        if !turn.hasNativeTiming {
            qualifiedEstimatedDurationMs = nil
            stepEstimatedTPS = nil
            estSpeedExclusion = .noNativeTiming
        } else if output < estimatedSpeedMinOutputTokens {
            qualifiedEstimatedDurationMs = nil
            stepEstimatedTPS = nil
            estSpeedExclusion = .tooFewOutputTokens
        } else if let totalMs = stepTotalDurationMs, totalMs >= estimatedSpeedMinDurationMs {
            let candidateTPS = Double(output) / (Double(totalMs) / 1_000.0)
            if candidateTPS <= estimatedSpeedMaxTPS {
                qualifiedEstimatedDurationMs = totalMs
                stepEstimatedTPS = candidateTPS
                estSpeedExclusion = nil
            } else {
                qualifiedEstimatedDurationMs = nil
                stepEstimatedTPS = nil
                estSpeedExclusion = .implausibleBurstSpike
            }
        } else {
            qualifiedEstimatedDurationMs = nil
            stepEstimatedTPS = nil
            estSpeedExclusion = .tooShortStreamingDuration
        }

        let turnCachingApplicable = resolution.supportsCaching
            || cacheRead > 0
            || cacheWrite5m > 0
            || cacheWrite1h > 0
            || turn.hasExplicitCacheFields
        let turnCacheHitRate: Double? = (turnCachingApplicable && turnPrompt > 0)
            ? Double(cacheRead) / Double(turnPrompt)
            : nil

        let requestDisplayName = resolvedPricing?.displayName ?? resolution.defaultDisplayName
        let record = UsageRequestRecord(
            turnKey: turn.turnKey,
            timestamp: turn.timestamp,
            canonicalFamilyID: familyID,
            displayName: requestDisplayName,
            rawModelID: turn.rawModelID,
            displayModelID: resolution.displayModelID,
            inputTokens: input,
            outputTokens: output,
            thinkingTokens: thinkingClamped,
            cacheReadTokens: cacheRead,
            cacheWrite5mTokens: cacheWrite5m,
            cacheWrite1hTokens: cacheWrite1h,
            totalPromptTokens: turnPrompt,
            totalTokens: turnTotal,
            cacheHitRate: turnCacheHitRate,
            ttftMs: validTTFTMs,
            streamingMs: validStreamingMs,
            totalDurationMs: stepTotalDurationMs,
            decodeTokensPerSecond: stepDecodeTPS,
            e2eTokensPerSecond: stepE2ETPS,
            estimatedTokensPerSecond: stepEstimatedTPS,
            estimatedSpeedExclusionReason: estSpeedExclusion,
            speedExclusionReason: speedExclusion,
            costBreakdown: costBreakdown,
            source: turn.source,
            responseID: turn.responseID
        )

        let timeBucketInfo = turn.timestamp.map { dayKeyCache.dayAndHourInfo(for: $0) }
        let resolvedDisplay: String? = {
            if let d = resolvedPricing?.displayName, !d.isEmpty {
                return d
            }
            return nil
        }()

        let meta = PreparedTurnMetadata(
            defaultDisplayName: resolution.defaultDisplayName,
            defaultProviderID: normalized.preferredProviders.first,
            resolvedDisplayName: resolvedDisplay,
            resolvedProviderID: resolvedPricing?.matchedProviderID,
            supportsCaching: resolution.supportsCaching,
            hasExplicitCacheFields: turn.hasExplicitCacheFields,
            qualifiedStreamingMs: qualifiedStreamingMs,
            qualifiedEstimatedDurationMs: qualifiedEstimatedDurationMs,
            dayKey: timeBucketInfo?.dayKey,
            dayStart: timeBucketInfo?.dayStart,
            hourKey: timeBucketInfo?.hourKey,
            hourStart: timeBucketInfo?.hourStart,
            hourOfDay: timeBucketInfo?.hourOfDay
        )
        return PreparedRecordPair(record: record, meta: meta)
    }

    internal struct PreparedTurnMetadata: Sendable {
        let defaultDisplayName: String
        let defaultProviderID: String?
        let resolvedDisplayName: String?
        let resolvedProviderID: String?
        let supportsCaching: Bool
        let hasExplicitCacheFields: Bool
        let qualifiedStreamingMs: Int64?
        let qualifiedEstimatedDurationMs: Int64?
        let dayKey: String?
        let dayStart: Date?
        let hourKey: String?
        let hourStart: Date?
        let hourOfDay: Int?
    }

    internal struct AggregationState {
        var collectHourlyBuckets: Bool

        init(includeHourlyBuckets: Bool = false) {
            self.collectHourlyBuckets = includeHourlyBuckets
        }

        mutating func stopCollectingHourlyBuckets() {
            collectHourlyBuckets = false
            hours.removeAll(keepingCapacity: false)
            hourIndexByKey.removeAll(keepingCapacity: false)
            lastHourKey = ""
            lastHourIndex = -1
        }

        var totalRequests = 0
        var pricedRequests = 0
        var unpricedRequests = 0
        var totalInputTokens: Int64 = 0
        var totalOutputTokens: Int64 = 0
        var totalThinkingTokens: Int64 = 0
        var totalCacheReadTokens: Int64 = 0
        var totalCacheWrite5mTokens: Int64 = 0
        var totalCacheWrite1hTokens: Int64 = 0
        var totalCostUSD: Decimal = 0

        var overallDecodeOutputSum: Int64 = 0
        var overallDecodeStreamingMsSum: Int64 = 0
        var overallE2EOutputSum: Int64 = 0
        var overallE2ETotalMsSum: Int64 = 0
        var overallEstSpeedOutputSum: Int64 = 0
        var overallEstSpeedDurationMsSum: Int64 = 0
        var overallTTFTSamples: [Int64] = []

        // Contiguous array storage + index maps guarantee strict in-place mutation with ZERO CoW
        // array/set cloning on `ttftSamples` / `observedTiers` / `resolvedDisplayNames`.
        var models: [ModelAccumulator] = []
        var modelIndexByID: [String: Int] = [:]
        var lastModelID: String = ""
        var lastModelIndex: Int = -1

        var days: [DailyAccumulator] = []
        var dayIndexByKey: [String: Int] = [:]
        var lastDayKey: String = ""
        var lastDayIndex: Int = -1

        var hours: [HourlyAccumulator] = []
        var hourIndexByKey: [String: Int] = [:]
        var lastHourKey: String = ""
        var lastHourIndex: Int = -1

        mutating func append(record: UsageRequestRecord, meta: PreparedTurnMetadata) {
            let input = record.inputTokens
            let output = record.outputTokens
            let thinking = record.thinkingTokens ?? 0
            let cacheRead = record.cacheReadTokens
            let cacheWrite5m = record.cacheWrite5mTokens
            let cacheWrite1h = record.cacheWrite1hTokens
            let turnCacheWrite = record.cacheWriteTokens
            let turnTotal = record.totalTokens

            totalRequests += 1
            totalInputTokens = UsageTokenLimits.saturatingAdd(totalInputTokens, input)
            totalOutputTokens = UsageTokenLimits.saturatingAdd(totalOutputTokens, output)
            totalThinkingTokens = UsageTokenLimits.saturatingAdd(totalThinkingTokens, thinking)
            totalCacheReadTokens = UsageTokenLimits.saturatingAdd(totalCacheReadTokens, cacheRead)
            totalCacheWrite5mTokens = UsageTokenLimits.saturatingAdd(totalCacheWrite5mTokens, cacheWrite5m)
            totalCacheWrite1hTokens = UsageTokenLimits.saturatingAdd(totalCacheWrite1hTokens, cacheWrite1h)

            if let turnUSD = record.costBreakdown.totalUSD {
                pricedRequests += 1
                totalCostUSD += turnUSD
            } else {
                unpricedRequests += 1
            }

            if let streamingMs = meta.qualifiedStreamingMs {
                overallDecodeOutputSum = UsageTokenLimits.saturatingAdd(overallDecodeOutputSum, output)
                overallDecodeStreamingMsSum = UsageTokenLimits.saturatingAdd(overallDecodeStreamingMsSum, streamingMs)
                if let ttft = record.ttftMs {
                    overallE2EOutputSum = UsageTokenLimits.saturatingAdd(overallE2EOutputSum, output)
                    let e2eStepMs = UsageTokenLimits.saturatingAdd(ttft, streamingMs)
                    overallE2ETotalMsSum = UsageTokenLimits.saturatingAdd(overallE2ETotalMsSum, e2eStepMs)
                }
            }
            if let estDurationMs = meta.qualifiedEstimatedDurationMs {
                overallEstSpeedOutputSum = UsageTokenLimits.saturatingAdd(overallEstSpeedOutputSum, output)
                overallEstSpeedDurationMsSum = UsageTokenLimits.saturatingAdd(overallEstSpeedDurationMsSum, estDurationMs)
            }
            if let ttft = record.ttftMs {
                overallTTFTSamples.append(ttft)
            }

            let familyID = record.canonicalFamilyID
            let modelIdx: Int
            if lastModelIndex >= 0 && lastModelID == familyID {
                modelIdx = lastModelIndex
            } else if let existingIdx = modelIndexByID[familyID] {
                modelIdx = existingIdx
                lastModelID = familyID
                lastModelIndex = existingIdx
            } else {
                modelIdx = models.count
                models.append(
                    ModelAccumulator(
                        canonicalFamilyID: familyID,
                        defaultDisplayName: meta.defaultDisplayName,
                        defaultProviderID: meta.defaultProviderID,
                        supportsCaching: meta.supportsCaching
                    )
                )
                modelIndexByID[familyID] = modelIdx
                lastModelID = familyID
                lastModelIndex = modelIdx
            }

            models[modelIdx].requestCount += 1
            models[modelIdx].inputTokens = UsageTokenLimits.saturatingAdd(models[modelIdx].inputTokens, input)
            models[modelIdx].outputTokens = UsageTokenLimits.saturatingAdd(models[modelIdx].outputTokens, output)
            models[modelIdx].thinkingTokens = UsageTokenLimits.saturatingAdd(models[modelIdx].thinkingTokens, thinking)
            models[modelIdx].cacheReadTokens = UsageTokenLimits.saturatingAdd(models[modelIdx].cacheReadTokens, cacheRead)
            models[modelIdx].cacheWrite5mTokens = UsageTokenLimits.saturatingAdd(models[modelIdx].cacheWrite5mTokens, cacheWrite5m)
            models[modelIdx].cacheWrite1hTokens = UsageTokenLimits.saturatingAdd(models[modelIdx].cacheWrite1hTokens, cacheWrite1h)
            if cacheRead > 0 || cacheWrite5m > 0 || cacheWrite1h > 0 {
                models[modelIdx].hasCacheActivity = true
            }
            if meta.hasExplicitCacheFields {
                models[modelIdx].hasExplicitCacheFields = true
            }
            if let streamingMs = meta.qualifiedStreamingMs {
                models[modelIdx].decodeOutputSum = UsageTokenLimits.saturatingAdd(models[modelIdx].decodeOutputSum, output)
                models[modelIdx].decodeStreamingMsSum = UsageTokenLimits.saturatingAdd(models[modelIdx].decodeStreamingMsSum, streamingMs)
                models[modelIdx].speedSampleCount += 1
                if let ttft = record.ttftMs {
                    models[modelIdx].e2eOutputSum = UsageTokenLimits.saturatingAdd(models[modelIdx].e2eOutputSum, output)
                    let e2eStepMs = UsageTokenLimits.saturatingAdd(ttft, streamingMs)
                    models[modelIdx].e2eTotalMsSum = UsageTokenLimits.saturatingAdd(models[modelIdx].e2eTotalMsSum, e2eStepMs)
                }
            }
            if let estDurationMs = meta.qualifiedEstimatedDurationMs {
                models[modelIdx].estSpeedOutputSum = UsageTokenLimits.saturatingAdd(models[modelIdx].estSpeedOutputSum, output)
                models[modelIdx].estSpeedDurationMsSum = UsageTokenLimits.saturatingAdd(models[modelIdx].estSpeedDurationMsSum, estDurationMs)
                models[modelIdx].estSpeedSampleCount += 1
            }
            if let ttft = record.ttftMs {
                models[modelIdx].ttftSamples.append(ttft)
            }
            if let turnUSD = record.costBreakdown.totalUSD, let tier = record.costBreakdown.provenance.sourceTier {
                models[modelIdx].totalCostUSD += turnUSD
                models[modelIdx].pricedRequestCount += 1
                models[modelIdx].observedTiers.insert(tier)
                if let ts = record.timestamp {
                    if let existingLatest = models[modelIdx].latestPricedTimestamp {
                        if ts > existingLatest {
                            models[modelIdx].latestPricedTimestamp = ts
                        }
                    } else {
                        models[modelIdx].latestPricedTimestamp = ts
                    }
                }
                if let resolvedDisplay = meta.resolvedDisplayName {
                    models[modelIdx].resolvedDisplayNames.insert(resolvedDisplay)
                }
                if let resolvedProvider = meta.resolvedProviderID {
                    models[modelIdx].resolvedProviderIDs.insert(resolvedProvider)
                }
            } else {
                models[modelIdx].unpricedRequestCount += 1
            }

            if let dayKey = meta.dayKey, let dayStart = meta.dayStart {
                let dayIdx: Int
                if lastDayIndex >= 0 && lastDayKey == dayKey {
                    dayIdx = lastDayIndex
                } else if let existingDayIdx = dayIndexByKey[dayKey] {
                    dayIdx = existingDayIdx
                    lastDayKey = dayKey
                    lastDayIndex = existingDayIdx
                } else {
                    dayIdx = days.count
                    days.append(DailyAccumulator(dayKey: dayKey, dayStart: dayStart))
                    dayIndexByKey[dayKey] = dayIdx
                    lastDayKey = dayKey
                    lastDayIndex = dayIdx
                }
                days[dayIdx].requestCount += 1
                days[dayIdx].inputTokens = UsageTokenLimits.saturatingAdd(days[dayIdx].inputTokens, input)
                days[dayIdx].outputTokens = UsageTokenLimits.saturatingAdd(days[dayIdx].outputTokens, output)
                days[dayIdx].cacheReadTokens = UsageTokenLimits.saturatingAdd(days[dayIdx].cacheReadTokens, cacheRead)
                days[dayIdx].cacheWriteTokens = UsageTokenLimits.saturatingAdd(days[dayIdx].cacheWriteTokens, turnCacheWrite)
                days[dayIdx].totalTokens = UsageTokenLimits.saturatingAdd(days[dayIdx].totalTokens, turnTotal)
                if let turnUSD = record.costBreakdown.totalUSD {
                    days[dayIdx].totalCostUSD += turnUSD
                    days[dayIdx].pricedRequestCount += 1
                } else {
                    days[dayIdx].unpricedRequestCount += 1
                }
            }

            if collectHourlyBuckets,
               let hourKey = meta.hourKey,
               let hourStart = meta.hourStart,
               let hourOfDay = meta.hourOfDay {
                let hourIdx: Int
                if lastHourIndex >= 0 && lastHourKey == hourKey {
                    hourIdx = lastHourIndex
                } else if let existingHourIdx = hourIndexByKey[hourKey] {
                    hourIdx = existingHourIdx
                    lastHourKey = hourKey
                    lastHourIndex = existingHourIdx
                } else {
                    hourIdx = hours.count
                    hours.append(HourlyAccumulator(hourKey: hourKey, hourStart: hourStart, hourOfDay: hourOfDay))
                    hourIndexByKey[hourKey] = hourIdx
                    lastHourKey = hourKey
                    lastHourIndex = hourIdx
                }
                hours[hourIdx].requestCount += 1
                hours[hourIdx].inputTokens = UsageTokenLimits.saturatingAdd(hours[hourIdx].inputTokens, input)
                hours[hourIdx].outputTokens = UsageTokenLimits.saturatingAdd(hours[hourIdx].outputTokens, output)
                hours[hourIdx].cacheReadTokens = UsageTokenLimits.saturatingAdd(hours[hourIdx].cacheReadTokens, cacheRead)
                hours[hourIdx].cacheWriteTokens = UsageTokenLimits.saturatingAdd(hours[hourIdx].cacheWriteTokens, turnCacheWrite)
                hours[hourIdx].totalTokens = UsageTokenLimits.saturatingAdd(hours[hourIdx].totalTokens, turnTotal)
                if let turnUSD = record.costBreakdown.totalUSD {
                    hours[hourIdx].totalCostUSD += turnUSD
                    hours[hourIdx].pricedRequestCount += 1
                } else {
                    hours[hourIdx].unpricedRequestCount += 1
                }
            }
        }

        func finalize(
            timeRange: UsageTimeRange,
            now: Date,
            requests: [UsageRequestRecord]
        ) -> UsageAggregateSnapshot {
            var overallCacheEligibleRead: Int64 = 0
            var overallCacheEligiblePrompt: Int64 = 0
            var summaries: [ModelUsageSummary] = []
            summaries.reserveCapacity(models.count)

            for acc in models {
                let promptA = UsageTokenLimits.saturatingAdd(acc.inputTokens, acc.cacheReadTokens)
                let promptB = UsageTokenLimits.saturatingAdd(acc.cacheWrite5mTokens, acc.cacheWrite1hTokens)
                let groupPrompt = UsageTokenLimits.saturatingAdd(promptA, promptB)
                let cachingApplicable = acc.supportsCaching
                    || acc.hasCacheActivity
                    || acc.hasExplicitCacheFields

                let cacheHitRate: Double?
                if cachingApplicable && groupPrompt > 0 {
                    cacheHitRate = Double(acc.cacheReadTokens) / Double(groupPrompt)
                    overallCacheEligibleRead = UsageTokenLimits.saturatingAdd(overallCacheEligibleRead, acc.cacheReadTokens)
                    overallCacheEligiblePrompt = UsageTokenLimits.saturatingAdd(overallCacheEligiblePrompt, groupPrompt)
                } else {
                    cacheHitRate = nil
                }

                let decodeTPS: Double? = acc.decodeStreamingMsSum > 0
                    ? Double(acc.decodeOutputSum) / (Double(acc.decodeStreamingMsSum) / 1_000.0)
                    : nil

                let e2eTPS: Double? = acc.e2eTotalMsSum > 0
                    ? Double(acc.e2eOutputSum) / (Double(acc.e2eTotalMsSum) / 1_000.0)
                    : nil

                let estTPS: Double? = acc.estSpeedDurationMsSum > 0
                    ? Double(acc.estSpeedOutputSum) / (Double(acc.estSpeedDurationMsSum) / 1_000.0)
                    : nil

                let medianTTFT = UsageAggregator.exactMedian(of: acc.ttftSamples)
                let provenance = UsageAggregator.summarizeProvenance(
                    pricedCount: acc.pricedRequestCount,
                    tiers: acc.observedTiers
                )
                let displayName = acc.resolvedDisplayNames.sorted().first ?? acc.defaultDisplayName
                let providerID = acc.resolvedProviderIDs.sorted().first ?? acc.defaultProviderID

                summaries.append(
                    ModelUsageSummary(
                        canonicalFamilyID: acc.canonicalFamilyID,
                        displayName: displayName,
                        providerID: providerID,
                        requestCount: acc.requestCount,
                        inputTokens: acc.inputTokens,
                        outputTokens: acc.outputTokens,
                        thinkingTokens: acc.thinkingTokens,
                        cacheReadTokens: acc.cacheReadTokens,
                        cacheWrite5mTokens: acc.cacheWrite5mTokens,
                        cacheWrite1hTokens: acc.cacheWrite1hTokens,
                        cacheHitRate: cacheHitRate,
                        decodeTokensPerSecond: decodeTPS,
                        e2eTokensPerSecond: e2eTPS,
                        estimatedTokensPerSecond: estTPS,
                        medianTTFTMs: medianTTFT,
                        speedSampleCount: acc.speedSampleCount,
                        estimatedSpeedSampleCount: acc.estSpeedSampleCount,
                        ttftSampleCount: acc.ttftSamples.count,
                        totalCostUSD: acc.pricedRequestCount > 0 ? acc.totalCostUSD : nil,
                        pricedRequestCount: acc.pricedRequestCount,
                        unpricedRequestCount: acc.unpricedRequestCount,
                        costProvenance: provenance,
                        latestPricedTimestamp: acc.latestPricedTimestamp
                    )
                )
            }

            let sortedModels = UsageAggregator.sortModels(summaries, by: .costDescending)

            let dailyBuckets = days
                .sorted { $0.dayKey < $1.dayKey }
                .map { acc in
                    DailyUsageBucket(
                        dayKey: acc.dayKey,
                        dayStart: acc.dayStart,
                        requestCount: acc.requestCount,
                        inputTokens: acc.inputTokens,
                        outputTokens: acc.outputTokens,
                        cacheReadTokens: acc.cacheReadTokens,
                        cacheWriteTokens: acc.cacheWriteTokens,
                        totalTokens: acc.totalTokens,
                        totalCostUSD: acc.totalCostUSD,
                        pricedRequestCount: acc.pricedRequestCount,
                        unpricedRequestCount: acc.unpricedRequestCount
                    )
                }

            let hourlyBuckets = hours
                .sorted { $0.hourKey < $1.hourKey }
                .map { acc in
                    HourlyUsageBucket(
                        hourKey: acc.hourKey,
                        hourStart: acc.hourStart,
                        hourOfDay: acc.hourOfDay,
                        requestCount: acc.requestCount,
                        inputTokens: acc.inputTokens,
                        outputTokens: acc.outputTokens,
                        cacheReadTokens: acc.cacheReadTokens,
                        cacheWriteTokens: acc.cacheWriteTokens,
                        totalTokens: acc.totalTokens,
                        totalCostUSD: acc.totalCostUSD
                    )
                }

            let overallCacheHitRate: Double? = overallCacheEligiblePrompt > 0
                ? Double(overallCacheEligibleRead) / Double(overallCacheEligiblePrompt)
                : nil

            let overallDecodeTPS: Double? = overallDecodeStreamingMsSum > 0
                ? Double(overallDecodeOutputSum) / (Double(overallDecodeStreamingMsSum) / 1_000.0)
                : nil

            let overallE2ETPS: Double? = overallE2ETotalMsSum > 0
                ? Double(overallE2EOutputSum) / (Double(overallE2ETotalMsSum) / 1_000.0)
                : nil

            let overallEstTPS: Double? = overallEstSpeedDurationMsSum > 0
                ? Double(overallEstSpeedOutputSum) / (Double(overallEstSpeedDurationMsSum) / 1_000.0)
                : nil

            let overallMedianTTFT = UsageAggregator.exactMedian(of: overallTTFTSamples)

            return UsageAggregateSnapshot(
                timeRange: timeRange,
                generatedAt: now,
                totalRequests: totalRequests,
                pricedRequests: pricedRequests,
                unpricedRequests: unpricedRequests,
                totalInputTokens: totalInputTokens,
                totalOutputTokens: totalOutputTokens,
                totalThinkingTokens: totalThinkingTokens,
                totalCacheReadTokens: totalCacheReadTokens,
                totalCacheWrite5mTokens: totalCacheWrite5mTokens,
                totalCacheWrite1hTokens: totalCacheWrite1hTokens,
                overallCacheHitRate: overallCacheHitRate,
                weightedDecodeTokensPerSecond: overallDecodeTPS,
                weightedE2ETokensPerSecond: overallE2ETPS,
                weightedEstimatedTokensPerSecond: overallEstTPS,
                medianTTFTMs: overallMedianTTFT,
                totalCostUSD: totalCostUSD,
                models: sortedModels,
                dailyBuckets: dailyBuckets,
                hourlyBuckets: hourlyBuckets,
                requests: requests
            )
        }
    }

    /// Filters and deterministically sorts per-request telemetry records.
    /// When `requests` is already in `.timeDescending` order (as emitted by `aggregate`),
    /// `.timeDescending` queries perform a single O(N) pass with zero re-sorting.
    public static func filterAndSortRequests(
        _ requests: [UsageRequestRecord],
        modelFamilyID: String? = nil,
        timingFilter: UsageRequestTimingFilter = .all,
        sortKey: UsageRequestSortKey = .timeDescending,
        assumePreSortedByTimeDescending: Bool = true
    ) -> [UsageRequestRecord] {
        guard !requests.isEmpty else { return [] }

        let hasFilter = (modelFamilyID != nil) || (timingFilter != .all)
        if sortKey == .timeDescending && assumePreSortedByTimeDescending {
            if !hasFilter {
                return requests
            }
            var bucket: [UsageRequestRecord] = []
            // Timed-only without a model filter often matches a large share of records; avoid repeated reallocations.
            bucket.reserveCapacity(modelFamilyID == nil ? requests.count : min(requests.count, 1_024))
            for record in requests {
                if let modelFamilyID, record.canonicalFamilyID != modelFamilyID {
                    continue
                }
                if timingFilter == .timedOnly && record.decodeTokensPerSecond == nil {
                    continue
                }
                bucket.append(record)
            }
            return bucket
        }

        return sortFilteredRequests(
            requests,
            modelFamilyID: modelFamilyID,
            timingFilter: timingFilter,
            by: sortKey
        )
    }

    /// Deterministically sorts per-request telemetry records (`nil` metrics always sort after non-nil).
    /// Sorts compact zero-ARC key/index tuples in cache-friendly contiguous storage instead of swapping
    /// ~350-byte ARC-heavy `UsageRequestRecord` structs in-place.
    public static func sortRequests(
        _ requests: [UsageRequestRecord],
        by sortKey: UsageRequestSortKey
    ) -> [UsageRequestRecord] {
        guard requests.count > 1 else { return requests }
        return sortFilteredRequests(
            requests,
            modelFamilyID: nil,
            timingFilter: .all,
            by: sortKey
        )
    }

    private struct DoubleMetricSortKey {
        let primary: Double
        let timestamp: Double
        let index: Int
        let hasPrimary: Bool
        let hasTimestamp: Bool
    }

    private struct Int64MetricSortKey {
        let primary: Int64
        let timestamp: Double
        let index: Int
        let hasTimestamp: Bool
    }

    private struct CostMetricSortKey {
        let cost: Decimal
        let totalTokens: Int64
        let timestamp: Double
        let index: Int
        let hasCost: Bool
        let hasTimestamp: Bool
    }

    private static func sortFilteredRequests(
        _ requests: [UsageRequestRecord],
        modelFamilyID: String?,
        timingFilter: UsageRequestTimingFilter,
        by sortKey: UsageRequestSortKey
    ) -> [UsageRequestRecord] {
        let estimatedCapacity = (modelFamilyID == nil && timingFilter == .all)
            ? requests.count
            : (modelFamilyID == nil ? requests.count : min(requests.count, 1_024))

        @inline(__always)
        func matches(_ record: UsageRequestRecord) -> Bool {
            if let modelFamilyID, record.canonicalFamilyID != modelFamilyID {
                return false
            }
            if timingFilter == .timedOnly && record.decodeTokensPerSecond == nil {
                return false
            }
            return true
        }

        switch sortKey {
        case .timeDescending:
            var keys: [TimeIndexSortKey] = []
            keys.reserveCapacity(estimatedCapacity)
            for idx in requests.indices {
                let rec = requests[idx]
                guard matches(rec) else { continue }
                if let ts = rec.timestamp {
                    keys.append(TimeIndexSortKey(timestamp: ts.timeIntervalSinceReferenceDate, index: idx, hasTimestamp: true))
                } else {
                    keys.append(TimeIndexSortKey(timestamp: 0, index: idx, hasTimestamp: false))
                }
            }
            keys.sort { lhs, rhs in
                if lhs.hasTimestamp != rhs.hasTimestamp {
                    return lhs.hasTimestamp
                }
                if lhs.hasTimestamp && lhs.timestamp != rhs.timestamp {
                    return lhs.timestamp > rhs.timestamp
                }
                return requests[lhs.index].turnKey > requests[rhs.index].turnKey
            }
            var result: [UsageRequestRecord] = []
            result.reserveCapacity(keys.count)
            for key in keys {
                result.append(requests[key.index])
            }
            return result

        case .decodeSpeedDescending, .estimatedSpeedDescending, .cacheHitRateDescending:
            var keys: [DoubleMetricSortKey] = []
            keys.reserveCapacity(estimatedCapacity)
            for idx in requests.indices {
                let rec = requests[idx]
                guard matches(rec) else { continue }
                let metric: Double?
                switch sortKey {
                case .decodeSpeedDescending:
                    metric = rec.decodeTokensPerSecond
                case .estimatedSpeedDescending:
                    metric = rec.estimatedTokensPerSecond
                default:
                    metric = rec.cacheHitRate
                }
                let ts = rec.timestamp
                keys.append(
                    DoubleMetricSortKey(
                        primary: metric ?? 0,
                        timestamp: ts?.timeIntervalSinceReferenceDate ?? 0,
                        index: idx,
                        hasPrimary: metric != nil,
                        hasTimestamp: ts != nil
                    )
                )
            }
            keys.sort { lhs, rhs in
                if lhs.hasPrimary != rhs.hasPrimary {
                    return lhs.hasPrimary
                }
                if lhs.hasPrimary && lhs.primary != rhs.primary {
                    return lhs.primary > rhs.primary
                }
                if lhs.hasTimestamp != rhs.hasTimestamp {
                    return lhs.hasTimestamp
                }
                if lhs.hasTimestamp && lhs.timestamp != rhs.timestamp {
                    return lhs.timestamp > rhs.timestamp
                }
                return requests[lhs.index].turnKey > requests[rhs.index].turnKey
            }
            var result: [UsageRequestRecord] = []
            result.reserveCapacity(keys.count)
            for key in keys {
                result.append(requests[key.index])
            }
            return result

        case .ttftAscending, .durationDescending:
            let ascending = (sortKey == .ttftAscending)
            var keys: [DoubleMetricSortKey] = []
            keys.reserveCapacity(estimatedCapacity)
            for idx in requests.indices {
                let rec = requests[idx]
                guard matches(rec) else { continue }
                let metricInt = ascending ? rec.ttftMs : rec.totalDurationMs
                let ts = rec.timestamp
                keys.append(
                    DoubleMetricSortKey(
                        primary: metricInt.map(Double.init) ?? 0,
                        timestamp: ts?.timeIntervalSinceReferenceDate ?? 0,
                        index: idx,
                        hasPrimary: metricInt != nil,
                        hasTimestamp: ts != nil
                    )
                )
            }
            keys.sort { lhs, rhs in
                if lhs.hasPrimary != rhs.hasPrimary {
                    return lhs.hasPrimary
                }
                if lhs.hasPrimary && lhs.primary != rhs.primary {
                    return ascending ? (lhs.primary < rhs.primary) : (lhs.primary > rhs.primary)
                }
                if lhs.hasTimestamp != rhs.hasTimestamp {
                    return lhs.hasTimestamp
                }
                if lhs.hasTimestamp && lhs.timestamp != rhs.timestamp {
                    return lhs.timestamp > rhs.timestamp
                }
                return requests[lhs.index].turnKey > requests[rhs.index].turnKey
            }
            var result: [UsageRequestRecord] = []
            result.reserveCapacity(keys.count)
            for key in keys {
                result.append(requests[key.index])
            }
            return result

        case .tokensDescending:
            var keys: [Int64MetricSortKey] = []
            keys.reserveCapacity(estimatedCapacity)
            for idx in requests.indices {
                let rec = requests[idx]
                guard matches(rec) else { continue }
                let ts = rec.timestamp
                keys.append(
                    Int64MetricSortKey(
                        primary: rec.totalTokens,
                        timestamp: ts?.timeIntervalSinceReferenceDate ?? 0,
                        index: idx,
                        hasTimestamp: ts != nil
                    )
                )
            }
            keys.sort { lhs, rhs in
                if lhs.primary != rhs.primary {
                    return lhs.primary > rhs.primary
                }
                if lhs.hasTimestamp != rhs.hasTimestamp {
                    return lhs.hasTimestamp
                }
                if lhs.hasTimestamp && lhs.timestamp != rhs.timestamp {
                    return lhs.timestamp > rhs.timestamp
                }
                return requests[lhs.index].turnKey > requests[rhs.index].turnKey
            }
            var result: [UsageRequestRecord] = []
            result.reserveCapacity(keys.count)
            for key in keys {
                result.append(requests[key.index])
            }
            return result

        case .costDescending:
            var keys: [CostMetricSortKey] = []
            keys.reserveCapacity(estimatedCapacity)
            for idx in requests.indices {
                let rec = requests[idx]
                guard matches(rec) else { continue }
                let cost = rec.totalCostUSD
                let ts = rec.timestamp
                keys.append(
                    CostMetricSortKey(
                        cost: cost ?? .zero,
                        totalTokens: rec.totalTokens,
                        timestamp: ts?.timeIntervalSinceReferenceDate ?? 0,
                        index: idx,
                        hasCost: cost != nil,
                        hasTimestamp: ts != nil
                    )
                )
            }
            keys.sort { lhs, rhs in
                if lhs.hasCost != rhs.hasCost {
                    return lhs.hasCost
                }
                if lhs.hasCost {
                    var lCost = lhs.cost
                    var rCost = rhs.cost
                    let cmp = NSDecimalCompare(&lCost, &rCost)
                    if cmp != .orderedSame {
                        return cmp == .orderedDescending
                    }
                }
                if lhs.totalTokens != rhs.totalTokens {
                    return lhs.totalTokens > rhs.totalTokens
                }
                if lhs.hasTimestamp != rhs.hasTimestamp {
                    return lhs.hasTimestamp
                }
                if lhs.hasTimestamp && lhs.timestamp != rhs.timestamp {
                    return lhs.timestamp > rhs.timestamp
                }
                return requests[lhs.index].turnKey > requests[rhs.index].turnKey
            }
            var result: [UsageRequestRecord] = []
            result.reserveCapacity(keys.count)
            for key in keys {
                result.append(requests[key.index])
            }
            return result
        }
    }

    /// Deterministically sorts model summary rows with `canonicalFamilyID` as the final tie-breaker.
    /// `nil` metrics always sort after non-nil metrics regardless of ascending/descending order.
    public static func sortModels(
        _ models: [ModelUsageSummary],
        by sortKey: UsageModelSortKey
    ) -> [ModelUsageSummary] {
        models.sorted { lhs, rhs in
            switch sortKey {
            case .costDescending:
                if let cmp = compareOptionalDescending(lhs.totalCostUSD, rhs.totalCostUSD) {
                    return cmp
                }
                if lhs.totalTokens != rhs.totalTokens {
                    return lhs.totalTokens > rhs.totalTokens
                }
                return lhs.canonicalFamilyID < rhs.canonicalFamilyID

            case .tokensDescending:
                if lhs.totalTokens != rhs.totalTokens {
                    return lhs.totalTokens > rhs.totalTokens
                }
                return lhs.canonicalFamilyID < rhs.canonicalFamilyID

            case .requestsDescending:
                if lhs.requestCount != rhs.requestCount {
                    return lhs.requestCount > rhs.requestCount
                }
                return lhs.canonicalFamilyID < rhs.canonicalFamilyID

            case .decodeSpeedDescending:
                if let cmp = compareOptionalDescending(lhs.decodeTokensPerSecond, rhs.decodeTokensPerSecond) {
                    return cmp
                }
                return lhs.canonicalFamilyID < rhs.canonicalFamilyID

            case .estimatedSpeedDescending:
                if let cmp = compareOptionalDescending(lhs.estimatedTokensPerSecond, rhs.estimatedTokensPerSecond) {
                    return cmp
                }
                return lhs.canonicalFamilyID < rhs.canonicalFamilyID

            case .ttftAscending:
                if let cmp = compareOptionalAscending(lhs.medianTTFTMs, rhs.medianTTFTMs) {
                    return cmp
                }
                return lhs.canonicalFamilyID < rhs.canonicalFamilyID

            case .cacheHitRateDescending:
                if let cmp = compareOptionalDescending(lhs.cacheHitRate, rhs.cacheHitRate) {
                    return cmp
                }
                return lhs.canonicalFamilyID < rhs.canonicalFamilyID

            case .nameAscending:
                let nameCmp = lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName)
                if nameCmp != .orderedSame {
                    return nameCmp == .orderedAscending
                }
                return lhs.canonicalFamilyID < rhs.canonicalFamilyID
            }
        }
    }

    /// Exact median of integer samples (`nil` when empty).
    /// Uses O(N) 3-way Dutch-National-Flag quickselect with median-of-three pivot and introsort fallback
    /// for bit-identical results to full sorting while avoiding 4x O(N log N) sorts in multi-range bundles.
    public static func exactMedian(of samples: [Int64]) -> Double? {
        let count = samples.count
        guard count > 0 else { return nil }
        if count == 1 {
            return Double(samples[0])
        }
        if count == 2 {
            return (Double(samples[0]) + Double(samples[1])) / 2.0
        }
        if count <= 32 {
            let sorted = samples.sorted()
            if count % 2 == 1 {
                return Double(sorted[count / 2])
            }
            return (Double(sorted[(count / 2) - 1]) + Double(sorted[count / 2])) / 2.0
        }

        var work = samples
        let upperIdx = count / 2
        quickselect3Way(&work, targetIndex: upperIdx)
        let upper = work[upperIdx]
        if count % 2 == 1 {
            return Double(upper)
        }
        // Every element in `work[0..<upperIdx]` is <= `upper`; the exact lower median is their maximum.
        var lower = work[0]
        for i in 1..<upperIdx {
            let v = work[i]
            if v > lower {
                lower = v
            }
        }
        return (Double(lower) + Double(upper)) / 2.0
    }

    private static func quickselect3Way(_ values: inout [Int64], targetIndex: Int) {
        var lo = 0
        var hi = values.count - 1
        var depthLimit = max(32, (Int.bitWidth - values.count.leadingZeroBitCount) * 3)

        while hi - lo > 16 {
            if depthLimit == 0 {
                values[lo...hi].sort()
                return
            }
            depthLimit -= 1

            let mid = lo + (hi - lo) / 2
            let a = values[lo]
            let b = values[mid]
            let c = values[hi]
            let pivot: Int64
            if (a <= b && b <= c) || (c <= b && b <= a) {
                pivot = b
            } else if (b <= a && a <= c) || (c <= a && a <= b) {
                pivot = a
            } else {
                pivot = c
            }

            // 3-way partition: [lo..<lt] < pivot, [lt...gt] == pivot, [(gt+1)...hi] > pivot
            var lt = lo
            var i = lo
            var gt = hi
            while i <= gt {
                let v = values[i]
                if v < pivot {
                    if i != lt {
                        values.swapAt(lt, i)
                    }
                    lt += 1
                    i += 1
                } else if v > pivot {
                    values.swapAt(i, gt)
                    gt -= 1
                } else {
                    i += 1
                }
            }

            if targetIndex < lt {
                hi = lt - 1
            } else if targetIndex > gt {
                lo = gt + 1
            } else {
                return
            }
        }

        if lo < hi {
            // Insertion sort on tiny residual range (<= 17 elements)
            for i in (lo + 1)...hi {
                let key = values[i]
                var j = i - 1
                while j >= lo && values[j] > key {
                    values[j + 1] = values[j]
                    j -= 1
                }
                values[j + 1] = key
            }
        }
    }

    // MARK: - Private Helpers

    private static func shouldPrefer(_ candidate: RawUsageTurn, over existing: RawUsageTurn) -> Bool {
        if candidate.source != existing.source {
            return candidate.source == .sqliteProtobuf
        }
        if candidate.hasNativeTiming != existing.hasNativeTiming {
            return candidate.hasNativeTiming
        }
        switch (candidate.timestamp, existing.timestamp) {
        case (.some, .none):
            return true
        case (.none, .some):
            return false
        case (.some(let l), .some(let r)) where l != r:
            return l > r
        default:
            break
        }
        if candidate.totalTokens != existing.totalTokens {
            return candidate.totalTokens > existing.totalTokens
        }
        if candidate.inputTokens != existing.inputTokens {
            return candidate.inputTokens > existing.inputTokens
        }
        return candidate.rawModelID > existing.rawModelID
    }

    private static func summarizeProvenance(
        pricedCount: Int,
        tiers: Set<PricingSourceTier>
    ) -> CostProvenance {
        guard pricedCount > 0, !tiers.isEmpty else {
            return .unpriced
        }
        if tiers.count == 1, let only = tiers.first {
            return .priced(only)
        }
        let priority: [PricingSourceTier] = [.modelsDev, .liteLLM, .bundled, .rateSchedule]
        for tier in priority where tiers.contains(tier) {
            return .priced(tier)
        }
        return .unpriced
    }

    /// DST-exact and timezone-exact per-pass calendar day & hour interval cache.
    /// Eliminates redundant ICU `Calendar.dateComponents` / `startOfDay` calls across thousands of turns
    /// sharing the same local calendar days while preserving exact 23h/25h DST day boundaries.
    private struct DayKeyCache {
        struct DayAndHourInfo {
            let dayKey: String
            let dayStart: Date
            let hourKey: String
            let hourStart: Date
            let hourOfDay: Int
        }

        private struct DayInterval {
            let start: Date
            let end: Date
            let dayKey: String
            let isStandard24HourDay: Bool
        }

        private let calendar: Calendar
        private var intervals: [DayInterval] = []
        private var lastIndex: Int = -1

        init(calendar: Calendar) {
            self.calendar = calendar
        }

        mutating func dayAndHourInfo(for date: Date) -> DayAndHourInfo {
            let interval = dayInterval(for: date)
            let hourOfDay: Int
            let hourStart: Date
            if interval.isStandard24HourDay {
                let offset = Int(date.timeIntervalSince(interval.start) / 3_600.0)
                let clamped = min(max(offset, 0), 23)
                hourOfDay = clamped
                hourStart = interval.start.addingTimeInterval(Double(clamped) * 3_600.0)
            } else if let hourInterval = calendar.dateInterval(of: .hour, for: date) {
                hourStart = hourInterval.start
                hourOfDay = calendar.component(.hour, from: hourInterval.start)
            } else {
                let offset = Int(date.timeIntervalSince(interval.start) / 3_600.0)
                let clamped = min(max(offset, 0), 23)
                hourOfDay = clamped
                hourStart = interval.start.addingTimeInterval(Double(clamped) * 3_600.0)
            }
            let hourKey = "\(interval.dayKey)T\(UsageAggregator.padded2(hourOfDay))"
            return DayAndHourInfo(
                dayKey: interval.dayKey,
                dayStart: interval.start,
                hourKey: hourKey,
                hourStart: hourStart,
                hourOfDay: hourOfDay
            )
        }

        private mutating func dayInterval(for date: Date) -> DayInterval {
            if lastIndex >= 0 {
                let last = intervals[lastIndex]
                if date >= last.start && date < last.end {
                    return last
                }
            }

            // Binary search sorted non-overlapping intervals by `start`
            var low = 0
            var high = intervals.count
            while low < high {
                let mid = low + (high - low) / 2
                if intervals[mid].start <= date {
                    low = mid + 1
                } else {
                    high = mid
                }
            }
            let candidate = low - 1
            if candidate >= 0 {
                let interval = intervals[candidate]
                if date >= interval.start && date < interval.end {
                    lastIndex = candidate
                    return interval
                }
            }

            let start: Date
            let end: Date
            if let dayInterval = calendar.dateInterval(of: .day, for: date), dayInterval.duration > 0 {
                start = dayInterval.start
                end = dayInterval.end
            } else {
                start = calendar.startOfDay(for: date)
                end = calendar.date(byAdding: .day, value: 1, to: start) ?? start.addingTimeInterval(86_400)
            }

            let comps = calendar.dateComponents([.year, .month, .day], from: start)
            let year = comps.year ?? 1970
            let month = comps.month ?? 1
            let day = comps.day ?? 1
            let key = "\(UsageAggregator.padded4(year))-\(UsageAggregator.padded2(month))-\(UsageAggregator.padded2(day))"
            let isStandard = abs(end.timeIntervalSince(start) - 86_400.0) < 0.5

            let newInterval = DayInterval(
                start: start,
                end: end,
                dayKey: key,
                isStandard24HourDay: isStandard
            )
            intervals.insert(newInterval, at: low)
            lastIndex = low
            return newInterval
        }
    }

    /// CC Switch-aligned concrete model ID resolution preserving tiered suffixes
    /// (e.g. `gemini-4-carbon-medium`, `gemini-4-hydrogen-tiered-high`) while mapping
    /// orchestrator aliases (`gemini-pro-orchestrator` -> `gemini-4-carbon`,
    /// `gemini-flash-worker-agy` -> `gemini-4-hydrogen`) when field 21 lacks a concrete tier.
    internal static func resolveDisplayModelID(
        rawModelID: String,
        displayLabel: String?,
        canonicalFamilyID: String
    ) -> String {
        let baseTrimmed = rawModelID.trimmingCharacters(in: .whitespacesAndNewlines)
        let baseLower = baseTrimmed.lowercased()
        let orchestratorMapped: String? = switch baseLower {
        case "gemini-pro-orchestrator":
            "gemini-4-carbon"
        case "gemini-pro-orchestrator-argon", "gemini-pro-orchestrator-g1-pro":
            "gemini-4-argon"
        case "gemini-pro-orchestrator-neon":
            "gemini-4-neon"
        case "gemini-flash-worker-agy":
            "gemini-4-hydrogen"
        default:
            nil
        }

        if let label = displayLabel {
            let candidate = modelIDOf(label)
            let candidateLower = candidate.lowercased()
            if !candidate.isEmpty && candidateLower != "unknown" {
                let isGenericOrchestratorLabel = orchestratorMapped != nil && (
                    isOrchestratorID(candidateLower)
                        || candidateLower == "gemini-flash"
                        || candidateLower == "gemini-flash-worker-agy"
                )
                if !isGenericOrchestratorLabel {
                    return candidate
                }
            }
        }

        if let orchestratorMapped {
            return orchestratorMapped
        }

        if !baseTrimmed.isEmpty
            && baseLower != "unknown"
            && !baseLower.hasPrefix("model_placeholder_") {
            return modelIDOf(baseTrimmed)
        }

        return canonicalFamilyID
    }

    private static func modelIDOf(_ display: String) -> String {
        let trimmed = display.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if !trimmed.contains(" ") {
            return trimmed
        }
        let lowered = trimmed
            .lowercased()
            .replacingOccurrences(of: " (", with: "-")
            .replacingOccurrences(of: "(", with: "")
            .replacingOccurrences(of: ")", with: "")
        return lowered
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: "-")
    }

    private static func isOrchestratorID(_ lowercasedID: String) -> Bool {
        switch lowercasedID {
        case "orchestrator-carbon",
             "orchestrator-argon",
             "orchestrator-neon",
             "gemini-pro-orchestrator",
             "gemini-pro-orchestrator-argon",
             "gemini-pro-orchestrator-g1-pro",
             "gemini-pro-orchestrator-neon":
            return true
        default:
            return false
        }
    }

    private static func padded4(_ value: Int) -> String {
        if value >= 1000 { return "\(value)" }
        if value >= 100 { return "0\(value)" }
        if value >= 10 { return "00\(value)" }
        return "000\(max(0, value))"
    }

    private static func padded2(_ value: Int) -> String {
        value >= 10 ? "\(value)" : "0\(max(0, value))"
    }

    private static func compareOptionalDescending<T: Comparable>(_ lhs: T?, _ rhs: T?) -> Bool? {
        switch (lhs, rhs) {
        case (.some(let l), .some(let r)):
            return l == r ? nil : l > r
        case (.some, .none):
            return true
        case (.none, .some):
            return false
        case (.none, .none):
            return nil
        }
    }

    private static func compareOptionalAscending<T: Comparable>(_ lhs: T?, _ rhs: T?) -> Bool? {
        switch (lhs, rhs) {
        case (.some(let l), .some(let r)):
            return l == r ? nil : l < r
        case (.some, .none):
            return true
        case (.none, .some):
            return false
        case (.none, .none):
            return nil
        }
    }

    private struct ModelLookupCacheKey: Hashable {
        let rawModelID: String
        let displayLabel: String?
    }

    private struct CachedModelResolution {
        let normalized: NormalizedModelID
        let preparedPricing: PricingCatalog.PreparedModelPricing?
        let defaultDisplayName: String
        let displayModelID: String
        let supportsCaching: Bool
    }

    internal struct ModelAccumulator {
        let canonicalFamilyID: String
        let defaultDisplayName: String
        let defaultProviderID: String?
        let supportsCaching: Bool
        var resolvedDisplayNames: Set<String> = []
        var resolvedProviderIDs: Set<String> = []
        var requestCount: Int = 0
        var inputTokens: Int64 = 0
        var outputTokens: Int64 = 0
        var thinkingTokens: Int64 = 0
        var cacheReadTokens: Int64 = 0
        var cacheWrite5mTokens: Int64 = 0
        var cacheWrite1hTokens: Int64 = 0
        var hasCacheActivity: Bool = false
        var hasExplicitCacheFields: Bool = false
        var decodeOutputSum: Int64 = 0
        var decodeStreamingMsSum: Int64 = 0
        var speedSampleCount: Int = 0
        var e2eOutputSum: Int64 = 0
        var e2eTotalMsSum: Int64 = 0
        var estSpeedOutputSum: Int64 = 0
        var estSpeedDurationMsSum: Int64 = 0
        var estSpeedSampleCount: Int = 0
        var ttftSamples: [Int64] = []
        var totalCostUSD: Decimal = 0
        var pricedRequestCount: Int = 0
        var unpricedRequestCount: Int = 0
        var observedTiers: Set<PricingSourceTier> = []
        var latestPricedTimestamp: Date? = nil
    }

    internal struct DailyAccumulator {
        let dayKey: String
        let dayStart: Date
        var requestCount: Int = 0
        var inputTokens: Int64 = 0
        var outputTokens: Int64 = 0
        var cacheReadTokens: Int64 = 0
        var cacheWriteTokens: Int64 = 0
        var totalTokens: Int64 = 0
        var totalCostUSD: Decimal = 0
        var pricedRequestCount: Int = 0
        var unpricedRequestCount: Int = 0
    }

    internal struct HourlyAccumulator {
        let hourKey: String
        let hourStart: Date
        let hourOfDay: Int
        var requestCount: Int = 0
        var inputTokens: Int64 = 0
        var outputTokens: Int64 = 0
        var cacheReadTokens: Int64 = 0
        var cacheWriteTokens: Int64 = 0
        var totalTokens: Int64 = 0
        var totalCostUSD: Decimal = 0
        var pricedRequestCount: Int = 0
        var unpricedRequestCount: Int = 0
    }
}

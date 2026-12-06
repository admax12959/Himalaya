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
    public let conversationMetadata: [String: UsageConversationMetadata]
    internal let rows: [UsageAggregator.PreparedTurnRow]
    internal let catalogs: UsageAggregator.SlotCatalogs
    internal let preparedPricingByFamilyID: [String: PricingCatalog.PreparedModelPricing]
    internal let incrementalState: UsageAggregator.IncrementalIndexState?

    internal init(
        records: [UsageRequestRecord],
        recordIndexByKey: [TurnKey: Int],
        rows: [UsageAggregator.PreparedTurnRow],
        catalogs: UsageAggregator.SlotCatalogs,
        preparedPricingByFamilyID: [String: PricingCatalog.PreparedModelPricing] = [:],
        conversationMetadata: [String: UsageConversationMetadata] = [:],
        incrementalState: UsageAggregator.IncrementalIndexState? = nil
    ) {
        self.records = records
        self.recordIndexByKey = recordIndexByKey
        self.rows = rows
        self.catalogs = catalogs
        self.preparedPricingByFamilyID = preparedPricingByFamilyID
        self.conversationMetadata = conversationMetadata
        self.incrementalState = incrementalState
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
        // `rows` is sorted by timestamp descending, with `!hasTimestamp` strictly at the end.
        let cutoffRef = cutoff.timeIntervalSinceReferenceDate
        var low = 0
        var high = rows.count
        while low < high {
            let mid = low + (high - low) / 2
            let r = rows[mid]
            if r.hasTimestamp && r.timestampRef >= cutoffRef {
                low = mid + 1
            } else {
                high = mid
            }
        }
        return low
    }

    private func firstIndexOlderThan(_ endExclusive: Date) -> Int {
        let endRef = endExclusive.timeIntervalSinceReferenceDate
        var low = 0
        var high = rows.count
        while low < high {
            let mid = low + (high - low) / 2
            let r = rows[mid]
            if r.hasTimestamp && r.timestampRef >= endRef {
                low = mid + 1
            } else {
                high = mid
            }
        }
        return low
    }

    /// Returns the matching index `Range<Int>` in `records` for `timeRange` relative to `now` in O(log N).
    public func windowRange(for timeRange: UsageTimeRange, now: Date) -> Range<Int> {
        0..<windowCount(for: timeRange, now: now)
    }

    /// Returns the matching index `Range<Int>` in `records` for `preset` relative to `now` in O(log N).
    public func windowRange(
        for preset: UsageRangePreset,
        now: Date,
        calendar: Calendar = .current
    ) -> Range<Int> {
        0..<windowCount(for: preset, now: now, calendar: calendar)
    }

    /// Returns the matching index `Range<Int>` in `records` for any `UsageTimeWindowSelection`
    /// using two-sided binary search on custom civil date ranges in O(log N) (B1).
    public func windowRange(
        for selection: UsageTimeWindowSelection,
        now: Date,
        calendar: Calendar = .current
    ) -> Range<Int> {
        switch selection {
        case .preset(let preset):
            return windowRange(for: preset, now: now, calendar: calendar)
        case .custom(let customRange):
            guard let interval = customRange.dateInterval(calendar: calendar) else {
                return 0..<0
            }
            let lower = firstIndexOlderThan(interval.end)
            let upper = prefixCount(since: interval.start)
            guard lower < upper else { return 0..<0 }
            return lower..<upper
        }
    }

    /// Returns a zero-copy `ArraySlice` of `records` matching `selection` relative to `now` in O(log N).
    public func requestsSlice(
        for selection: UsageTimeWindowSelection,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> ArraySlice<UsageRequestRecord> {
        records[windowRange(for: selection, now: now, calendar: calendar)]
    }

    /// Aggregates a single `UsageTimeWindowSelection` (preset or custom civil date range) over its matching `Range<Int>`.
    public func aggregate(
        selection: UsageTimeWindowSelection,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> UsageAggregateSnapshot {
        switch selection {
        case .preset(let preset):
            return aggregate(preset: preset, now: now, calendar: calendar)
        case .custom(let customRange):
            let range = windowRange(for: selection, now: now, calendar: calendar)
            let mappedRange = selection.equivalentTimeRange
            let interval = customRange.dateInterval(calendar: calendar)
            let (burnRate, burnDetail) = UsageAggregator.computeRolling5hBurnRateWithDetail(
                now: now,
                epochHours: catalogs.epochHours
            )
            let windowBounds = UsageAggregator.WindowBoundsInfo.from(
                interval: interval,
                calendar: catalogs.calendar
            )
            let historicalRhythm = UsageAggregator.buildHistoricalRhythm(
                matrixCells: catalogs.allHistoryMatrixCells,
                days: catalogs.allHistoryDays,
                timestampedTurnCount: catalogs.allHistoryTimestampedTurnCount,
                windowBounds: windowBounds,
                basePairs: catalogs.baseWeekdayHourPairs,
                referenceNow: now,
                calendar: catalogs.calendar
            )
            guard !range.isEmpty else {
                return UsageAggregateSnapshot.empty(
                    timeRange: mappedRange,
                    generatedAt: now,
                    calendar: catalogs.calendar,
                    rolling5hBurnRate: burnRate,
                    rolling5hBurnRateDetail: burnDetail,
                    historicalRhythm: historicalRhythm,
                    metadataAvailability: catalogs.metadataAvailability
                )
            }
            var state = UsageAggregator.AggregationState(
                includeHourlyBuckets: customRange.usesHourlyTrend,
                catalogs: catalogs
            )
            for i in range {
                state.append(recordIndex: i, requestIndex: i - range.lowerBound, row: rows[i])
            }
            let windowRequests = (range.lowerBound == 0 && range.upperBound == records.count)
                ? records
                : Array(records[range])
            let paddingWindow = UsageAggregator.TrendPaddingWindow.forCustomRange(
                customRange,
                now: now,
                calendar: catalogs.calendar
            )
            return state.finalize(
                timeRange: mappedRange,
                cutoffDate: interval?.start,
                windowEndExclusive: interval?.end,
                trendPaddingWindow: paddingWindow,
                now: now,
                requests: windowRequests,
                precomputedBurnRate: burnRate,
                precomputedBurnRateDetail: burnDetail,
                precomputedHistoricalRhythm: historicalRhythm
            )
        }
    }

    /// Aggregates a single CC Switch-aligned `UsageRangePreset` over the matching prefix `0..<windowCount`.
    public func aggregate(
        preset: UsageRangePreset,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> UsageAggregateSnapshot {
        let end = windowCount(for: preset, now: now, calendar: calendar)
        let mappedRange = preset.equivalentTimeRange
        let cutoff = preset.cutoffDate(relativeTo: now, calendar: calendar)
        let (burnRate, burnDetail) = UsageAggregator.computeRolling5hBurnRateWithDetail(
            now: now,
            epochHours: catalogs.epochHours
        )
        let windowBounds = UsageAggregator.WindowBoundsInfo.from(
            cutoffDate: cutoff,
            now: now,
            calendar: catalogs.calendar
        )
        let historicalRhythm = UsageAggregator.buildHistoricalRhythm(
            matrixCells: catalogs.allHistoryMatrixCells,
            days: catalogs.allHistoryDays,
            timestampedTurnCount: catalogs.allHistoryTimestampedTurnCount,
            windowBounds: windowBounds,
            basePairs: catalogs.baseWeekdayHourPairs,
            referenceNow: now,
            calendar: catalogs.calendar
        )
        guard end > 0 else {
            return UsageAggregateSnapshot.empty(
                timeRange: mappedRange,
                generatedAt: now,
                calendar: catalogs.calendar,
                rolling5hBurnRate: burnRate,
                rolling5hBurnRateDetail: burnDetail,
                historicalRhythm: historicalRhythm,
                metadataAvailability: catalogs.metadataAvailability
            )
        }
        var state = UsageAggregator.AggregationState(
            includeHourlyBuckets: preset.isHourlyChart,
            catalogs: catalogs
        )
        for i in 0..<end {
            state.append(recordIndex: i, row: rows[i])
        }
        let windowRequests = (end == records.count) ? records : Array(records[0..<end])
        let paddingWindow = UsageAggregator.TrendPaddingWindow.forPreset(
            preset,
            cutoffDate: cutoff,
            now: now,
            calendar: catalogs.calendar
        )
        return state.finalize(
            timeRange: mappedRange,
            cutoffDate: cutoff,
            trendPaddingWindow: paddingWindow,
            now: now,
            requests: windowRequests,
            precomputedBurnRate: burnRate,
            precomputedBurnRateDetail: burnDetail,
            precomputedHistoricalRhythm: historicalRhythm
        )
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

    /// Returns a zero-copy `ArraySlice` of `records` matching `timeRange` relative to `now` in O(log N).
    public func requestsSlice(for timeRange: UsageTimeRange, now: Date = Date()) -> ArraySlice<UsageRequestRecord> {
        records[0..<windowCount(for: timeRange, now: now)]
    }

    /// O(1) lookup of a request record belonging to an arbitrary index `range` (e.g. custom date slice, B1).
    public func record(for key: TurnKey, inRange range: Range<Int>) -> UsageRequestRecord? {
        guard let idx = recordIndexByKey[key],
              range.contains(idx),
              idx >= 0,
              idx < records.count else {
            return nil
        }
        return records[idx]
    }

    /// O(1) lookup of a request record belonging to the active prefix window (`0..<windowCount`).
    public func record(for key: TurnKey, inWindowCount windowCount: Int) -> UsageRequestRecord? {
        guard windowCount > 0 else { return nil }
        return record(for: key, inRange: 0..<min(windowCount, records.count))
    }

    /// Aggregates a single `UsageTimeRange` over the matching prefix `0..<windowCount`.
    public func aggregate(
        timeRange: UsageTimeRange,
        now: Date = Date()
    ) -> UsageAggregateSnapshot {
        let end = windowCount(for: timeRange, now: now)
        let cutoff = timeRange.cutoffDate(relativeTo: now)
        let (burnRate, burnDetail) = UsageAggregator.computeRolling5hBurnRateWithDetail(
            now: now,
            epochHours: catalogs.epochHours
        )
        let windowBounds = UsageAggregator.WindowBoundsInfo.from(
            cutoffDate: cutoff,
            now: now,
            calendar: catalogs.calendar
        )
        let historicalRhythm = UsageAggregator.buildHistoricalRhythm(
            matrixCells: catalogs.allHistoryMatrixCells,
            days: catalogs.allHistoryDays,
            timestampedTurnCount: catalogs.allHistoryTimestampedTurnCount,
            windowBounds: windowBounds,
            basePairs: catalogs.baseWeekdayHourPairs,
            referenceNow: now,
            calendar: catalogs.calendar
        )
        guard end > 0 else {
            return UsageAggregateSnapshot.empty(
                timeRange: timeRange,
                generatedAt: now,
                calendar: catalogs.calendar,
                rolling5hBurnRate: burnRate,
                rolling5hBurnRateDetail: burnDetail,
                historicalRhythm: historicalRhythm,
                metadataAvailability: catalogs.metadataAvailability
            )
        }
        var state = UsageAggregator.AggregationState(
            includeHourlyBuckets: timeRange == .day24h,
            catalogs: catalogs
        )
        for i in 0..<end {
            state.append(recordIndex: i, row: rows[i])
        }
        let windowRequests = (end == records.count) ? records : Array(records[0..<end])
        let paddingWindow = UsageAggregator.TrendPaddingWindow.forTimeRange(
            timeRange,
            cutoffDate: cutoff,
            now: now
        )
        return state.finalize(
            timeRange: timeRange,
            cutoffDate: cutoff,
            trendPaddingWindow: paddingWindow,
            now: now,
            requests: windowRequests,
            precomputedBurnRate: burnRate,
            precomputedBurnRateDetail: burnDetail,
            precomputedHistoricalRhythm: historicalRhythm
        )
    }

    /// Aggregates all four `UsageTimeRange` windows (`24H`, `7D`, `30D`, `All`) in one single O(N) prefix pass.
    /// Deduplicates identical prefix lengths across adjacent windows so each distinct slice is allocated at most once
    /// and full-length windows share `records` directly via Swift CoW with zero extra copies.
    public func aggregateAllRanges(now: Date = Date()) -> UsageTimeRangeSnapshotBundle {
        let end24h = windowCount(for: .day24h, now: now)
        let end7d = windowCount(for: .days7, now: now)
        let end30d = windowCount(for: .days30, now: now)
        let endAll = records.count
        let (burnRate, burnDetail) = UsageAggregator.computeRolling5hBurnRateWithDetail(
            now: now,
            epochHours: catalogs.epochHours
        )

        var cachedPrefixEnd = -1
        var cachedPrefixRequests: [UsageRequestRecord] = []
        func sharedPrefixRequests(end: Int) -> [UsageRequestRecord] {
            if end == endAll {
                return records
            }
            if end == cachedPrefixEnd {
                return cachedPrefixRequests
            }
            let slice = Array(records[0..<end])
            cachedPrefixEnd = end
            cachedPrefixRequests = slice
            return slice
        }

        func rhythm(for cutoff: Date?) -> UsageHistoricalRhythmSnapshot {
            let bounds = UsageAggregator.WindowBoundsInfo.from(
                cutoffDate: cutoff,
                now: now,
                calendar: catalogs.calendar
            )
            return UsageAggregator.buildHistoricalRhythm(
                matrixCells: catalogs.allHistoryMatrixCells,
                days: catalogs.allHistoryDays,
                timestampedTurnCount: catalogs.allHistoryTimestampedTurnCount,
                windowBounds: bounds,
                basePairs: catalogs.baseWeekdayHourPairs,
                referenceNow: now,
                calendar: catalogs.calendar
            )
        }

        var state = UsageAggregator.AggregationState(
            includeHourlyBuckets: true,
            catalogs: catalogs
        )

        let cutoff24h = UsageTimeRange.day24h.cutoffDate(relativeTo: now)
        let rhythm24h = rhythm(for: cutoff24h)
        for i in 0..<end24h {
            state.append(recordIndex: i, row: rows[i])
        }
        let snap24h: UsageAggregateSnapshot = end24h == 0
            ? UsageAggregateSnapshot.empty(
                timeRange: .day24h,
                generatedAt: now,
                calendar: catalogs.calendar,
                rolling5hBurnRate: burnRate,
                rolling5hBurnRateDetail: burnDetail,
                historicalRhythm: rhythm24h,
                metadataAvailability: catalogs.metadataAvailability
            )
            : state.finalize(
                timeRange: .day24h,
                cutoffDate: cutoff24h,
                trendPaddingWindow: UsageAggregator.TrendPaddingWindow.forTimeRange(.day24h, cutoffDate: cutoff24h, now: now),
                now: now,
                requests: sharedPrefixRequests(end: end24h),
                precomputedBurnRate: burnRate,
                precomputedBurnRateDetail: burnDetail,
                precomputedHistoricalRhythm: rhythm24h
            )

        // Multi-day windows plot daily buckets; disable hourly accumulation beyond 24H to stay O(1) per day.
        state.stopCollectingHourlyBuckets()

        let cutoff7d = UsageTimeRange.days7.cutoffDate(relativeTo: now)
        let rhythm7d = rhythm(for: cutoff7d)
        let snap7d: UsageAggregateSnapshot
        if end7d == 0 {
            snap7d = UsageAggregateSnapshot.empty(
                timeRange: .days7,
                generatedAt: now,
                calendar: catalogs.calendar,
                rolling5hBurnRate: burnRate,
                rolling5hBurnRateDetail: burnDetail,
                historicalRhythm: rhythm7d,
                metadataAvailability: catalogs.metadataAvailability
            )
        } else {
            for i in end24h..<end7d {
                state.append(recordIndex: i, row: rows[i])
            }
            snap7d = state.finalize(
                timeRange: .days7,
                cutoffDate: cutoff7d,
                trendPaddingWindow: UsageAggregator.TrendPaddingWindow.forTimeRange(.days7, cutoffDate: cutoff7d, now: now),
                now: now,
                requests: sharedPrefixRequests(end: end7d),
                precomputedBurnRate: burnRate,
                precomputedBurnRateDetail: burnDetail,
                precomputedHistoricalRhythm: rhythm7d
            )
        }

        let cutoff30d = UsageTimeRange.days30.cutoffDate(relativeTo: now)
        let rhythm30d = rhythm(for: cutoff30d)
        let snap30d: UsageAggregateSnapshot
        if end30d == 0 {
            snap30d = UsageAggregateSnapshot.empty(
                timeRange: .days30,
                generatedAt: now,
                calendar: catalogs.calendar,
                rolling5hBurnRate: burnRate,
                rolling5hBurnRateDetail: burnDetail,
                historicalRhythm: rhythm30d,
                metadataAvailability: catalogs.metadataAvailability
            )
        } else {
            for i in end7d..<end30d {
                state.append(recordIndex: i, row: rows[i])
            }
            snap30d = state.finalize(
                timeRange: .days30,
                cutoffDate: cutoff30d,
                trendPaddingWindow: UsageAggregator.TrendPaddingWindow.forTimeRange(.days30, cutoffDate: cutoff30d, now: now),
                now: now,
                requests: sharedPrefixRequests(end: end30d),
                precomputedBurnRate: burnRate,
                precomputedBurnRateDetail: burnDetail,
                precomputedHistoricalRhythm: rhythm30d
            )
        }

        let rhythmAll = rhythm(for: nil)
        let snapAll: UsageAggregateSnapshot
        if endAll == 0 {
            snapAll = UsageAggregateSnapshot.empty(
                timeRange: .all,
                generatedAt: now,
                calendar: catalogs.calendar,
                rolling5hBurnRate: burnRate,
                rolling5hBurnRateDetail: burnDetail,
                historicalRhythm: rhythmAll,
                metadataAvailability: catalogs.metadataAvailability
            )
        } else {
            for i in end30d..<endAll {
                state.append(recordIndex: i, row: rows[i])
            }
            snapAll = state.finalize(
                timeRange: .all,
                cutoffDate: nil,
                trendPaddingWindow: nil,
                now: now,
                requests: records,
                precomputedBurnRate: burnRate,
                precomputedBurnRateDetail: burnDetail,
                precomputedHistoricalRhythm: rhythmAll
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

        let (burnRate, burnDetail) = UsageAggregator.computeRolling5hBurnRateWithDetail(
            now: now,
            epochHours: catalogs.epochHours
        )
        var cachedPrefixEnd = -1
        var cachedPrefixRequests: [UsageRequestRecord] = []
        func sharedPrefixRequests(end: Int) -> [UsageRequestRecord] {
            if end == endAll {
                return records
            }
            if end == cachedPrefixEnd {
                return cachedPrefixRequests
            }
            let slice = Array(records[0..<end])
            cachedPrefixEnd = end
            cachedPrefixRequests = slice
            return slice
        }

        func rhythm(for cutoff: Date?, reusing previousRhythm: UsageHistoricalRhythmSnapshot) -> UsageHistoricalRhythmSnapshot {
            UsageAggregator.resliceHistoricalRhythm(
                reusing: previousRhythm,
                catalogs: catalogs,
                cutoffDate: cutoff,
                now: now
            )
        }

        var state = UsageAggregator.AggregationState(
            includeHourlyBuckets: need24h,
            catalogs: catalogs
        )
        var cursor = 0

        let snap24h: UsageAggregateSnapshot
        if need24h {
            let cutoff24h = UsageTimeRange.day24h.cutoffDate(relativeTo: now)
            let rhythm24h = rhythm(for: cutoff24h, reusing: previous.day24h.historicalRhythm)
            let target = min(end24h, maxEnd)
            while cursor < target {
                state.append(recordIndex: cursor, row: rows[cursor])
                cursor += 1
            }
            snap24h = end24h == 0
                ? UsageAggregateSnapshot.empty(
                    timeRange: .day24h,
                    generatedAt: now,
                    calendar: catalogs.calendar,
                    rolling5hBurnRate: burnRate,
                    rolling5hBurnRateDetail: burnDetail,
                    historicalRhythm: rhythm24h,
                    metadataAvailability: catalogs.metadataAvailability
                )
                : state.finalize(
                    timeRange: .day24h,
                    cutoffDate: cutoff24h,
                    trendPaddingWindow: UsageAggregator.TrendPaddingWindow.forTimeRange(.day24h, cutoffDate: cutoff24h, now: now),
                    now: now,
                    requests: sharedPrefixRequests(end: end24h),
                    precomputedBurnRate: burnRate,
                    precomputedBurnRateDetail: burnDetail,
                    precomputedHistoricalRhythm: rhythm24h,
                    previousCalendarHeatmap: previous.day24h.calendarHeatmap
                )
        } else {
            snap24h = previous.day24h
        }

        state.stopCollectingHourlyBuckets()

        let snap7d: UsageAggregateSnapshot
        if need7d {
            let cutoff7d = UsageTimeRange.days7.cutoffDate(relativeTo: now)
            let rhythm7d = rhythm(for: cutoff7d, reusing: previous.days7.historicalRhythm)
            if end7d == 0 {
                snap7d = UsageAggregateSnapshot.empty(
                    timeRange: .days7,
                    generatedAt: now,
                    calendar: catalogs.calendar,
                    rolling5hBurnRate: burnRate,
                    rolling5hBurnRateDetail: burnDetail,
                    historicalRhythm: rhythm7d,
                    metadataAvailability: catalogs.metadataAvailability
                )
            } else {
                let target = min(end7d, maxEnd)
                while cursor < target {
                    state.append(recordIndex: cursor, row: rows[cursor])
                    cursor += 1
                }
                snap7d = state.finalize(
                    timeRange: .days7,
                    cutoffDate: cutoff7d,
                    trendPaddingWindow: UsageAggregator.TrendPaddingWindow.forTimeRange(.days7, cutoffDate: cutoff7d, now: now),
                    now: now,
                    requests: sharedPrefixRequests(end: end7d),
                    precomputedBurnRate: burnRate,
                    precomputedBurnRateDetail: burnDetail,
                    precomputedHistoricalRhythm: rhythm7d,
                    previousCalendarHeatmap: previous.days7.calendarHeatmap
                )
            }
        } else {
            snap7d = previous.days7
        }

        let snap30d: UsageAggregateSnapshot
        if need30d {
            let cutoff30d = UsageTimeRange.days30.cutoffDate(relativeTo: now)
            let rhythm30d = rhythm(for: cutoff30d, reusing: previous.days30.historicalRhythm)
            if end30d == 0 {
                snap30d = UsageAggregateSnapshot.empty(
                    timeRange: .days30,
                    generatedAt: now,
                    calendar: catalogs.calendar,
                    rolling5hBurnRate: burnRate,
                    rolling5hBurnRateDetail: burnDetail,
                    historicalRhythm: rhythm30d,
                    metadataAvailability: catalogs.metadataAvailability
                )
            } else {
                let target = min(end30d, maxEnd)
                while cursor < target {
                    state.append(recordIndex: cursor, row: rows[cursor])
                    cursor += 1
                }
                snap30d = state.finalize(
                    timeRange: .days30,
                    cutoffDate: cutoff30d,
                    trendPaddingWindow: UsageAggregator.TrendPaddingWindow.forTimeRange(.days30, cutoffDate: cutoff30d, now: now),
                    now: now,
                    requests: sharedPrefixRequests(end: end30d),
                    precomputedBurnRate: burnRate,
                    precomputedBurnRateDetail: burnDetail,
                    precomputedHistoricalRhythm: rhythm30d,
                    previousCalendarHeatmap: previous.days30.calendarHeatmap
                )
            }
        } else {
            snap30d = previous.days30
        }

        let snapAll: UsageAggregateSnapshot
        if needAll {
            let rhythmAll = rhythm(for: nil, reusing: previous.all.historicalRhythm)
            if endAll == 0 {
                snapAll = UsageAggregateSnapshot.empty(
                    timeRange: .all,
                    generatedAt: now,
                    calendar: catalogs.calendar,
                    rolling5hBurnRate: burnRate,
                    rolling5hBurnRateDetail: burnDetail,
                    historicalRhythm: rhythmAll,
                    metadataAvailability: catalogs.metadataAvailability
                )
            } else {
                while cursor < endAll {
                    state.append(recordIndex: cursor, row: rows[cursor])
                    cursor += 1
                }
                snapAll = state.finalize(
                    timeRange: .all,
                    cutoffDate: nil,
                    trendPaddingWindow: nil,
                    now: now,
                    requests: records,
                    precomputedBurnRate: burnRate,
                    precomputedBurnRateDetail: burnDetail,
                    precomputedHistoricalRhythm: rhythmAll,
                    previousCalendarHeatmap: previous.all.calendarHeatmap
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
        return computeTurnCost(
            input: UsageTokenLimits.clampField(turn.inputTokens),
            output: UsageTokenLimits.clampField(turn.outputTokens),
            cacheRead: UsageTokenLimits.clampField(turn.cacheReadTokens),
            cacheWrite5m: UsageTokenLimits.clampField(turn.cacheWriteTokens),
            cacheWrite1h: UsageTokenLimits.clampField(turn.cacheWrite1hTokens),
            totalPrompt: turn.totalPromptTokens,
            preparedOutcome: outcome
        ).breakdown
    }

    private struct TurnCostComputation {
        let breakdown: TurnCostBreakdown
        let cacheNetSavingsUSD: Decimal
        let longContextSurchargeUSD: Decimal

        static let unpriced = TurnCostComputation(
            breakdown: .unpriced,
            cacheNetSavingsUSD: .zero,
            longContextSurchargeUSD: .zero
        )
    }

    private static func computeTurnCost(
        input: Int64,
        output: Int64,
        cacheRead: Int64,
        cacheWrite5m: Int64,
        cacheWrite1h: Int64,
        totalPrompt: Int64,
        preparedOutcome outcome: PricingCatalog.PreparedPricingOutcome
    ) -> TurnCostComputation {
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

        // Exact FinOps cache net savings: baseline uncached cost of all prompt tokens at the turn's
        // effective input rate minus actual prompt cost (input + cacheRead + cacheWrite5m + cacheWrite1h).
        // Signed honestly: negative when cache write overhead exceeds cache read discount.
        let cacheNetSavingsUSD: Decimal
        if cacheRead > 0 || cacheWrite5m > 0 || cacheWrite1h > 0 {
            let baselinePromptUSD = tokenCostUSD(tokens: totalPrompt, ratePerMillion: rates.inputRate)
            var actualPromptUSD = inputUSD
            if cacheReadUSD != .zero { actualPromptUSD += cacheReadUSD }
            if cacheWrite5mUSD != .zero { actualPromptUSD += cacheWrite5mUSD }
            if cacheWrite1hUSD != .zero { actualPromptUSD += cacheWrite1hUSD }
            cacheNetSavingsUSD = baselinePromptUSD - actualPromptUSD
        } else {
            cacheNetSavingsUSD = .zero
        }

        // Exact FinOps long-context (>threshold) surcharge relative to base-tier counterfactual cost.
        let longContextSurchargeUSD: Decimal
        if useAbove {
            let base = outcome.baseEffectiveRates
            var baseTotalUSD = tokenCostUSD(tokens: input, ratePerMillion: base.inputRate)
            let baseOutputUSD = tokenCostUSD(tokens: output, ratePerMillion: base.outputRate)
            let baseCacheReadUSD = tokenCostUSD(tokens: cacheRead, ratePerMillion: base.cacheReadRate)
            let baseCacheWrite5mUSD = tokenCostUSD(tokens: cacheWrite5m, ratePerMillion: base.cacheWrite5mRate)
            let baseCacheWrite1hUSD = tokenCostUSD(tokens: cacheWrite1h, ratePerMillion: base.cacheWrite1hRate)
            if baseOutputUSD != .zero { baseTotalUSD += baseOutputUSD }
            if baseCacheReadUSD != .zero { baseTotalUSD += baseCacheReadUSD }
            if baseCacheWrite5mUSD != .zero { baseTotalUSD += baseCacheWrite5mUSD }
            if baseCacheWrite1hUSD != .zero { baseTotalUSD += baseCacheWrite1hUSD }
            longContextSurchargeUSD = totalUSD - baseTotalUSD
        } else {
            longContextSurchargeUSD = .zero
        }

        let breakdown = TurnCostBreakdown(
            totalUSD: totalUSD,
            inputUSD: inputUSD,
            outputUSD: outputUSD,
            cacheReadUSD: cacheReadUSD,
            cacheWrite5mUSD: cacheWrite5mUSD,
            cacheWrite1hUSD: cacheWrite1hUSD,
            usedAboveThresholdRates: useAbove,
            provenance: outcome.resolved.provenance
        )
        return TurnCostComputation(
            breakdown: breakdown,
            cacheNetSavingsUSD: cacheNetSavingsUSD,
            longContextSurchargeUSD: longContextSurchargeUSD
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
        assumeDeduplicated: Bool = false,
        conversationMetadata: [String: UsageConversationMetadata] = [:]
    ) -> UsagePreparedIndex {
        let resolver = ConversationTreeResolver(metadata: conversationMetadata)
        let prepared = buildPreparedPairsAndOrder(
            turns: turns,
            catalog: catalog,
            cutoff: nil,
            calendar: calendar,
            assumeDeduplicated: assumeDeduplicated,
            conversationResolver: resolver,
            captureIncrementalState: true
        )

        var records: [UsageRequestRecord] = []
        var rows: [PreparedTurnRow] = []
        var sourceTurns: [RawUsageTurn] = []
        var indexByKey: [TurnKey: Int] = [:]
        var rareDecimalsByRecordIndex: [Int: RareTurnDecimals] = [:]
        records.reserveCapacity(prepared.order.count)
        rows.reserveCapacity(prepared.order.count)
        sourceTurns.reserveCapacity(prepared.order.count)
        indexByKey.reserveCapacity(prepared.order.count)

        for (outIdx, key) in prepared.order.enumerated() {
            let item = prepared.pairs[key.index]
            records.append(item.record)
            rows.append(item.row)
            sourceTurns.append(item.sourceTurn)
            indexByKey[item.record.turnKey] = outIdx
            if let rare = item.rareDecimals {
                rareDecimalsByRecordIndex[outIdx] = rare
            }
        }

        let catalogs = prepared.slotBuilder.finalize(
            calendar: calendar,
            epochHours: prepared.epochHours,
            metadataAvailability: UsageMetadataAvailability.from(summaryCount: conversationMetadata.count),
            rareDecimalsByRecordIndex: rareDecimalsByRecordIndex,
            allHistoryMatrixCells: prepared.allHistoryMatrixCells,
            allHistoryDays: prepared.allHistoryDays,
            allHistoryTimestampedTurnCount: prepared.allHistoryTimestampedTurnCount
        )

        let incrementalState: IncrementalIndexState? = prepared.incrementalArtifacts.map { artifacts in
            IncrementalIndexState(
                pricingCatalog: catalog,
                sourceTurns: sourceTurns,
                modelCache: artifacts.modelCache,
                dayKeyCache: artifacts.dayKeyCache,
                slotLookups: prepared.slotBuilder.exportLookupMaps(),
                conversationResolver: resolver,
                sharedGenCounts: artifacts.sharedGenCounts,
                familyAnchors: artifacts.familyAnchors,
                tierAnchors: artifacts.tierAnchors,
                familyBounds: artifacts.familyBounds,
                tierBounds: artifacts.tierBounds
            )
        }

        return UsagePreparedIndex(
            records: records,
            recordIndexByKey: indexByKey,
            rows: rows,
            catalogs: catalogs,
            preparedPricingByFamilyID: prepared.pricingByFamily,
            conversationMetadata: conversationMetadata,
            incrementalState: incrementalState
        )
    }

    /// Incrementally updates an existing `UsagePreparedIndex` in O(Delta) heavy work when a small set of new
    /// or modified turns arrives (or in O(1)/O(N) metadata-only work when only `conversationMetadata` changed),
    /// preserving 100% bit-exact equivalence with a fresh `prepareIndex(...)` call across H-PATE v2 envelopes,
    /// `SharedGenerationKey` groups, pricing resolution, calendar buckets, and sort order.
    ///
    /// Automatically falls back to a full `prepareIndex(...)` rebuild (returning `usedIncrementalPath == false`)
    /// whenever `previous` or `turns` is empty, `pricingCatalog` or `calendar` changed, any existing turn was
    /// deleted (or replaced with empty usage), or the delta exceeds `max(128, previous.records.count / 8)`.
    public static func updatePreparedIndex(
        previous: UsagePreparedIndex,
        turns: [RawUsageTurn],
        pricingCatalog: PricingCatalog,
        calendar: Calendar = .current,
        conversationMetadata: [String: UsageConversationMetadata] = [:]
    ) -> (index: UsagePreparedIndex, usedIncrementalPath: Bool) {
        @inline(__always)
        func fullRebuild() -> (index: UsagePreparedIndex, usedIncrementalPath: Bool) {
            let full = prepareIndex(
                turns: turns,
                catalog: pricingCatalog,
                calendar: calendar,
                assumeDeduplicated: false,
                conversationMetadata: conversationMetadata
            )
            return (full, false)
        }

        guard !previous.records.isEmpty,
              !turns.isEmpty,
              calendar == previous.catalogs.calendar,
              let prevState = previous.incrementalState,
              prevState.sourceTurns.count == previous.records.count,
              prevState.pricingCatalog == pricingCatalog else {
            return fullRebuild()
        }

        let previousCount = previous.records.count
        var seenMask = [UInt8](repeating: 0, count: previousCount)
        var seenExistingCount = 0
        var modifiedByPrevIdx: [Int: RawUsageTurn] = [:]
        var addedByKey: [TurnKey: RawUsageTurn] = [:]

        for turn in turns {
            let key = turn.turnKey
            if let prevIdx = previous.recordIndexByKey[key] {
                let state = seenMask[prevIdx]
                if state == 0 {
                    seenExistingCount += 1
                    if turn == prevState.sourceTurns[prevIdx] {
                        seenMask[prevIdx] = 1
                    } else {
                        seenMask[prevIdx] = 2
                        modifiedByPrevIdx[prevIdx] = turn
                    }
                } else if state == 1 {
                    let existing = prevState.sourceTurns[prevIdx]
                    if turn != existing && shouldPrefer(turn, over: existing) {
                        seenMask[prevIdx] = 2
                        modifiedByPrevIdx[prevIdx] = turn
                    }
                } else if let existing = modifiedByPrevIdx[prevIdx] {
                    if shouldPrefer(turn, over: existing) {
                        if turn == prevState.sourceTurns[prevIdx] {
                            seenMask[prevIdx] = 1
                            modifiedByPrevIdx.removeValue(forKey: prevIdx)
                        } else {
                            modifiedByPrevIdx[prevIdx] = turn
                        }
                    }
                }
            } else if let existing = addedByKey[key] {
                if shouldPrefer(turn, over: existing) {
                    addedByKey[key] = turn
                }
            } else {
                addedByKey[key] = turn
            }
        }

        // Any deleted existing turn forces a full rebuild.
        guard seenExistingCount == previousCount else {
            return fullRebuild()
        }

        // Replacing an existing non-empty turn with an empty-usage turn effectively deletes it -> full rebuild.
        for modifiedTurn in modifiedByPrevIdx.values where modifiedTurn.isEmptyUsage {
            return fullRebuild()
        }

        var addedTurns: [RawUsageTurn] = []
        if !addedByKey.isEmpty {
            addedTurns.reserveCapacity(addedByKey.count)
            for turn in addedByKey.values where !turn.isEmptyUsage {
                addedTurns.append(turn)
            }
        }

        let deltaCount = modifiedByPrevIdx.count + addedTurns.count
        let maxDelta = max(128, previousCount / 8)
        guard deltaCount <= maxDelta else {
            return fullRebuild()
        }

        let metadataChanged = (conversationMetadata != previous.conversationMetadata)
        if deltaCount == 0 {
            if !metadataChanged {
                return (previous, true)
            }
            let updated = rebuildConversationMetadataOnly(
                previous: previous,
                prevState: prevState,
                conversationMetadata: conversationMetadata
            )
            return (updated, true)
        }

        // Incremental fast path: 0 < deltaCount <= max(128, previousCount / 8), zero deletions.
        var modelCache = prevState.modelCache
        var dayKeyCache = prevState.dayKeyCache
        var sharedGenCounts = prevState.sharedGenCounts
        var familyAnchors = prevState.familyAnchors
        var tierAnchors = prevState.tierAnchors
        var familyBounds = prevState.familyBounds
        var tierBounds = prevState.tierBounds

        let resolver = metadataChanged
            ? ConversationTreeResolver(metadata: conversationMetadata)
            : prevState.conversationResolver
        var slotBuilder = SlotCatalogBuilder(
            from: previous.catalogs,
            lookups: prevState.slotLookups,
            resetConversationSlots: metadataChanged
        )

        var touchedSharedGenKeys: Set<SharedGenerationKey> = []
        var affectedFamilies: Set<String> = []
        var invalidatedFamilies: Set<String> = []
        var deltaEntries: [(turn: RawUsageTurn, resolution: CachedModelResolution)] = []
        deltaEntries.reserveCapacity(deltaCount)

        for (prevIdx, newTurn) in modifiedByPrevIdx {
            let oldTurn = prevState.sourceTurns[prevIdx]
            let oldFamilyID = previous.records[prevIdx].canonicalFamilyID
            invalidatedFamilies.insert(oldFamilyID)
            affectedFamilies.insert(oldFamilyID)

            let newRes = resolveCachedModel(
                rawModelID: newTurn.rawModelID,
                displayLabel: newTurn.displayLabel,
                catalog: pricingCatalog,
                modelCache: &modelCache
            )
            affectedFamilies.insert(newRes.normalized.canonicalFamilyID)
            deltaEntries.append((turn: newTurn, resolution: newRes))

            let oldKey = sharedGenKey(for: oldTurn)
            let newKey = sharedGenKey(for: newTurn)
            if oldKey != newKey {
                if let ok = oldKey {
                    let prev = sharedGenCounts[ok] ?? 0
                    let next = max(0, prev - 1)
                    if next == 0 {
                        sharedGenCounts.removeValue(forKey: ok)
                    } else {
                        sharedGenCounts[ok] = next
                    }
                    touchedSharedGenKeys.insert(ok)
                }
                if let nk = newKey {
                    sharedGenCounts[nk, default: 0] += 1
                    touchedSharedGenKeys.insert(nk)
                }
            }
        }

        for newTurn in addedTurns {
            let newRes = resolveCachedModel(
                rawModelID: newTurn.rawModelID,
                displayLabel: newTurn.displayLabel,
                catalog: pricingCatalog,
                modelCache: &modelCache
            )
            affectedFamilies.insert(newRes.normalized.canonicalFamilyID)
            deltaEntries.append((turn: newTurn, resolution: newRes))

            if let nk = sharedGenKey(for: newTurn) {
                sharedGenCounts[nk, default: 0] += 1
                touchedSharedGenKeys.insert(nk)
            }
        }

        var flippedSharedGenKeys: Set<SharedGenerationKey> = []
        for key in touchedSharedGenKeys {
            let wasShared = (prevState.sharedGenCounts[key] ?? 0) >= 2
            let isShared = (sharedGenCounts[key] ?? 0) >= 2
            if wasShared != isShared {
                flippedSharedGenKeys.insert(key)
            }
        }

        var survivingFlippedIndices: Set<Int> = []
        if !flippedSharedGenKeys.isEmpty {
            for prevIdx in 0..<previousCount where seenMask[prevIdx] == 1 {
                let turn = prevState.sourceTurns[prevIdx]
                if let key = sharedGenKey(for: turn), flippedSharedGenKeys.contains(key) {
                    survivingFlippedIndices.insert(prevIdx)
                    let famID = previous.records[prevIdx].canonicalFamilyID
                    invalidatedFamilies.insert(famID)
                    affectedFamilies.insert(famID)
                }
            }
        }

        // Update H-PATE v2 anchor pools:
        // - For any family that lost an existing anchor (modified turn or shared-gen flip), rebuild that family's pools cleanly.
        // - For all other families (99.9% of incremental updates), append ONLY the delta turns' anchors in O(Delta).
        if !invalidatedFamilies.isEmpty {
            for famID in invalidatedFamilies {
                familyAnchors.removeValue(forKey: famID)
                for tier in UsageEffortTier.allCases {
                    tierAnchors.removeValue(forKey: CalibrationTierKey(familyID: famID, effortTier: tier))
                }
            }
            var invalidatedModelSlots: Set<Int32> = []
            invalidatedModelSlots.reserveCapacity(invalidatedFamilies.count)
            for famID in invalidatedFamilies {
                if let slot = prevState.slotLookups.modelSlotByFamilyID[famID] {
                    invalidatedModelSlots.insert(slot)
                }
            }
            if !invalidatedModelSlots.isEmpty {
                for prevIdx in 0..<previousCount where seenMask[prevIdx] == 1 {
                    let row = previous.rows[prevIdx]
                    guard invalidatedModelSlots.contains(row.modelSlot) else { continue }
                    appendAnchorIfEligible(
                        turn: prevState.sourceTurns[prevIdx],
                        familyID: previous.records[prevIdx].canonicalFamilyID,
                        effortTier: UsageEffortTier.fromSlotIndex(row.effortSlot),
                        sharedGenCounts: sharedGenCounts,
                        familyAnchors: &familyAnchors,
                        tierAnchors: &tierAnchors
                    )
                }
            }
        }

        for entry in deltaEntries {
            appendAnchorIfEligible(
                turn: entry.turn,
                familyID: entry.resolution.normalized.canonicalFamilyID,
                effortTier: entry.resolution.effortTier,
                sharedGenCounts: sharedGenCounts,
                familyAnchors: &familyAnchors,
                tierAnchors: &tierAnchors
            )
        }

        // Recompute adaptive envelopes ONLY for affected families and track exact `(modelSlot, effortSlot)` pairs
        // whose effective `(lowerDecodeTPS, upperDecodeTPS)` actually changed.
        var changedModelSlotEffortMask: [Int32: UInt8] = [:]
        for famID in affectedFamilies {
            let oldFamBounds = prevState.familyBounds[famID]
            let newFamBounds = familyAnchors[famID].flatMap { computeBounds(from: $0) }
            if let newFamBounds {
                familyBounds[famID] = newFamBounds
            } else {
                familyBounds.removeValue(forKey: famID)
            }

            var changedMask: UInt8 = 0
            for tier in UsageEffortTier.allCases {
                let tierKey = CalibrationTierKey(familyID: famID, effortTier: tier)
                let oldTierBounds = prevState.tierBounds[tierKey]
                let newTierBounds = tierAnchors[tierKey].flatMap { computeBounds(from: $0) }
                if let newTierBounds {
                    tierBounds[tierKey] = newTierBounds
                } else {
                    tierBounds.removeValue(forKey: tierKey)
                }

                let oldEffective = oldTierBounds ?? oldFamBounds ?? SpeedEnvelopeBounds.coldStartDefault
                let newEffective = newTierBounds ?? newFamBounds ?? SpeedEnvelopeBounds.coldStartDefault
                if newEffective != oldEffective {
                    changedMask |= (UInt8(1) << tier.slotIndex)
                }
            }

            if changedMask != 0, let existingModelSlot = prevState.slotLookups.modelSlotByFamilyID[famID] {
                changedModelSlotEffortMask[existingModelSlot] = changedMask
            }
        }

        // Prepare ONLY the Delta new/modified turns (normalizing via modelCache, pricing via preparedPricing, bucketing via dayKeyCache).
        var deltaPrepared: [PreparedRecordPair] = []
        deltaPrepared.reserveCapacity(deltaEntries.count)
        for entry in deltaEntries {
            let turn = entry.turn
            let famID = entry.resolution.normalized.canonicalFamilyID
            let tierKey = CalibrationTierKey(familyID: famID, effortTier: entry.resolution.effortTier)
            let bounds = tierBounds[tierKey] ?? familyBounds[famID] ?? SpeedEnvelopeBounds.coldStartDefault
            let isShared = sharedGenKey(for: turn).map { (sharedGenCounts[$0] ?? 0) >= 2 } ?? false
            if let pair = prepareTurn(
                turn,
                catalog: pricingCatalog,
                conversationResolver: resolver,
                modelCache: &modelCache,
                dayKeyCache: &dayKeyCache,
                slotBuilder: &slotBuilder,
                lowerDecodeTPS: bounds.lowerDecodeTPS,
                upperDecodeTPS: bounds.upperDecodeTPS,
                isSharedGenerationTiming: isShared
            ) {
                deltaPrepared.append(pair)
            }
        }

        deltaPrepared.sort { lhs, rhs in
            isRowOrderedBefore(
                lhsHasTimestamp: lhs.row.hasTimestamp,
                lhsTimestampRef: lhs.row.timestampRef,
                lhsTurnKey: lhs.record.turnKey,
                rhsHasTimestamp: rhs.row.hasTimestamp,
                rhsTimestampRef: rhs.row.timestampRef,
                rhsTurnKey: rhs.record.turnKey
            )
        }

        // Merge pre-sorted surviving historical rows and sorted Delta rows in O(N + Delta) instead of O(N log N).
        let finalCount = (previousCount - modifiedByPrevIdx.count) + deltaPrepared.count
        var newRecords: [UsageRequestRecord] = []
        var newRows: [PreparedTurnRow] = []
        var newSourceTurns: [RawUsageTurn] = []
        var newIndexByKey: [TurnKey: Int] = [:]
        var newRareDecimalsByRecordIndex: [Int: RareTurnDecimals] = [:]
        newRecords.reserveCapacity(finalCount)
        newRows.reserveCapacity(finalCount)
        newSourceTurns.reserveCapacity(finalCount)
        newIndexByKey.reserveCapacity(finalCount)

        let hasAnySpeedRefresh = !changedModelSlotEffortMask.isEmpty || !survivingFlippedIndices.isEmpty
        let hasPrevRareDecimals = !previous.catalogs.rareDecimalsByRecordIndex.isEmpty

        var prevCursor = 0
        var deltaCursor = 0

        @inline(__always)
        func advancePrevCursor() {
            while prevCursor < previousCount && seenMask[prevCursor] != 1 {
                prevCursor += 1
            }
        }
        advancePrevCursor()

        func emitSurviving(prevIdx: Int) {
            let outIdx = newRecords.count
            var rec = previous.records[prevIdx]
            var row = previous.rows[prevIdx]
            let turn = prevState.sourceTurns[prevIdx]

            if hasAnySpeedRefresh && turn.hasNativeTiming {
                let tierChanged: Bool = {
                    guard let mask = changedModelSlotEffortMask[row.modelSlot] else { return false }
                    return (mask & (UInt8(1) << row.effortSlot)) != 0
                }()
                let flipped = survivingFlippedIndices.contains(prevIdx)
                if tierChanged || flipped {
                    let famID = rec.canonicalFamilyID
                    let effortTier = UsageEffortTier.fromSlotIndex(row.effortSlot)
                    let tierKey = CalibrationTierKey(familyID: famID, effortTier: effortTier)
                    let bounds = tierBounds[tierKey] ?? familyBounds[famID] ?? SpeedEnvelopeBounds.coldStartDefault
                    let isShared = sharedGenKey(for: turn).map { (sharedGenCounts[$0] ?? 0) >= 2 } ?? false
                    let eval = evaluateTurnSpeed(
                        hasNativeTiming: turn.hasNativeTiming,
                        output: row.outputTokens,
                        validStreamingMs: rec.streamingMs,
                        stepTotalDurationMs: rec.totalDurationMs,
                        lowerDecodeTPS: bounds.lowerDecodeTPS,
                        upperDecodeTPS: bounds.upperDecodeTPS,
                        isSharedGenerationTiming: isShared
                    )
                    let newQualStreaming = eval.qualifiedStreamingMs ?? -1
                    let newQualE2E = eval.qualifiedE2EDurationMs ?? -1
                    if rec.decodeTokensPerSecond != eval.stepDecodeTPS
                        || rec.e2eTokensPerSecond != eval.stepE2ETPS
                        || rec.estimatedSpeedExclusionReason != eval.estSpeedExclusion
                        || rec.speedExclusionReason != eval.speedExclusion
                        || rec.speedMeasurementKind != eval.speedMeasurementKind
                        || row.qualifiedStreamingMs != newQualStreaming
                        || row.qualifiedE2EDurationMs != newQualE2E {
                        rec = updatingSpeed(on: rec, with: eval)
                        row = row.withSpeedTiming(
                            qualifiedStreamingMs: newQualStreaming,
                            qualifiedE2EDurationMs: newQualE2E
                        )
                    }
                }
            }

            if metadataChanged {
                let resolvedConv = resolver.resolveConversation(turn.conversationID)
                let sessionSlot = slotBuilder.internSession(
                    rootConversationID: resolvedConv.rootConversationID,
                    resolver: resolver
                )
                let subagentSlot: Int32
                if turn.conversationID != resolvedConv.rootConversationID {
                    subagentSlot = slotBuilder.internSubagent(
                        conversationID: turn.conversationID,
                        agentName: resolvedConv.subagentName ?? fallbackSubagentName(for: turn.conversationID),
                        nestingDepth: max(1, resolvedConv.effectiveDepth),
                        sessionSlot: sessionSlot
                    )
                } else {
                    subagentSlot = -1
                }
                let effectiveSurface: UsageClientSurface = {
                    if let s = turn.clientSurface, s != .unknown {
                        return s
                    }
                    return resolver.clientSurface(
                        for: turn.conversationID,
                        rootConversationID: resolvedConv.rootConversationID
                    )
                }()
                row = row.withConversationSlots(
                    sessionSlot: sessionSlot,
                    subagentSlot: subagentSlot,
                    surfaceSlot: surfaceSlotIndex(for: effectiveSurface)
                )
            }

            newRecords.append(rec)
            newRows.append(row)
            newSourceTurns.append(turn)
            newIndexByKey[rec.turnKey] = outIdx
            if hasPrevRareDecimals, row.hasRareDecimalFallback,
               let rare = previous.catalogs.rareDecimalsByRecordIndex[prevIdx] {
                newRareDecimalsByRecordIndex[outIdx] = rare
            }
        }

        func emitDelta(_ pair: PreparedRecordPair) {
            let outIdx = newRecords.count
            newRecords.append(pair.record)
            newRows.append(pair.row)
            newSourceTurns.append(pair.sourceTurn)
            newIndexByKey[pair.record.turnKey] = outIdx
            if let rare = pair.rareDecimals {
                newRareDecimalsByRecordIndex[outIdx] = rare
            }
        }

        while prevCursor < previousCount && deltaCursor < deltaPrepared.count {
            let pRow = previous.rows[prevCursor]
            let pKey = previous.records[prevCursor].turnKey
            let dPair = deltaPrepared[deltaCursor]
            if isRowOrderedBefore(
                lhsHasTimestamp: dPair.row.hasTimestamp,
                lhsTimestampRef: dPair.row.timestampRef,
                lhsTurnKey: dPair.record.turnKey,
                rhsHasTimestamp: pRow.hasTimestamp,
                rhsTimestampRef: pRow.timestampRef,
                rhsTurnKey: pKey
            ) {
                emitDelta(dPair)
                deltaCursor += 1
            } else {
                emitSurviving(prevIdx: prevCursor)
                prevCursor += 1
                advancePrevCursor()
            }
        }
        while deltaCursor < deltaPrepared.count {
            emitDelta(deltaPrepared[deltaCursor])
            deltaCursor += 1
        }
        while prevCursor < previousCount {
            emitSurviving(prevIdx: prevCursor)
            prevCursor += 1
            advancePrevCursor()
        }

        // Update sorted epoch-hour buckets: O(Delta log H) merge for pure additions, O(N) rebuild when turns were modified.
        let updatedEpochHours: [EpochHourRecord]
        if modifiedByPrevIdx.isEmpty {
            updatedEpochHours = mergingEpochHours(
                previous.catalogs.epochHours,
                adding: deltaPrepared
            )
        } else {
            updatedEpochHours = rebuildEpochHours(
                rows: newRows,
                rareDecimalsByRecordIndex: newRareDecimalsByRecordIndex
            )
        }

        let (updatedHistoryMatrix, updatedHistoryDays, updatedHistoryTurnCount) = rebuildHistoricalRhythmCatalog(
            rows: newRows,
            days: slotBuilder.days,
            rareDecimalsByRecordIndex: newRareDecimalsByRecordIndex
        )

        var pricingByFamily = previous.preparedPricingByFamilyID
        for entry in deltaEntries {
            if let prepared = entry.resolution.preparedPricing {
                pricingByFamily[entry.resolution.normalized.canonicalFamilyID] = prepared
            }
        }

        let catalogs = slotBuilder.finalize(
            calendar: calendar,
            epochHours: updatedEpochHours,
            metadataAvailability: UsageMetadataAvailability.from(summaryCount: conversationMetadata.count),
            rareDecimalsByRecordIndex: newRareDecimalsByRecordIndex,
            allHistoryMatrixCells: updatedHistoryMatrix,
            allHistoryDays: updatedHistoryDays,
            allHistoryTimestampedTurnCount: updatedHistoryTurnCount
        )
        let nextIncrementalState = IncrementalIndexState(
            pricingCatalog: pricingCatalog,
            sourceTurns: newSourceTurns,
            modelCache: modelCache,
            dayKeyCache: dayKeyCache,
            slotLookups: slotBuilder.exportLookupMaps(),
            conversationResolver: resolver,
            sharedGenCounts: sharedGenCounts,
            familyAnchors: familyAnchors,
            tierAnchors: tierAnchors,
            familyBounds: familyBounds,
            tierBounds: tierBounds
        )
        let updatedIndex = UsagePreparedIndex(
            records: newRecords,
            recordIndexByKey: newIndexByKey,
            rows: newRows,
            catalogs: catalogs,
            preparedPricingByFamilyID: pricingByFamily,
            conversationMetadata: conversationMetadata,
            incrementalState: nextIncrementalState
        )
        return (updatedIndex, true)
    }

    private static func rebuildConversationMetadataOnly(
        previous: UsagePreparedIndex,
        prevState: IncrementalIndexState,
        conversationMetadata: [String: UsageConversationMetadata]
    ) -> UsagePreparedIndex {
        let resolver = ConversationTreeResolver(metadata: conversationMetadata)
        var slotBuilder = SlotCatalogBuilder(
            from: previous.catalogs,
            lookups: prevState.slotLookups,
            resetConversationSlots: true
        )

        var newRows: [PreparedTurnRow] = []
        newRows.reserveCapacity(previous.rows.count)
        for idx in previous.rows.indices {
            let turn = prevState.sourceTurns[idx]
            let row = previous.rows[idx]
            let resolvedConv = resolver.resolveConversation(turn.conversationID)
            let sessionSlot = slotBuilder.internSession(
                rootConversationID: resolvedConv.rootConversationID,
                resolver: resolver
            )
            let subagentSlot: Int32
            if turn.conversationID != resolvedConv.rootConversationID {
                subagentSlot = slotBuilder.internSubagent(
                    conversationID: turn.conversationID,
                    agentName: resolvedConv.subagentName ?? fallbackSubagentName(for: turn.conversationID),
                    nestingDepth: max(1, resolvedConv.effectiveDepth),
                    sessionSlot: sessionSlot
                )
            } else {
                subagentSlot = -1
            }
            let effectiveSurface: UsageClientSurface = {
                if let s = turn.clientSurface, s != .unknown {
                    return s
                }
                return resolver.clientSurface(
                    for: turn.conversationID,
                    rootConversationID: resolvedConv.rootConversationID
                )
            }()
            newRows.append(
                row.withConversationSlots(
                    sessionSlot: sessionSlot,
                    subagentSlot: subagentSlot,
                    surfaceSlot: surfaceSlotIndex(for: effectiveSurface)
                )
            )
        }

        let catalogs = slotBuilder.finalize(
            calendar: previous.catalogs.calendar,
            epochHours: previous.catalogs.epochHours,
            metadataAvailability: UsageMetadataAvailability.from(summaryCount: conversationMetadata.count),
            rareDecimalsByRecordIndex: previous.catalogs.rareDecimalsByRecordIndex,
            allHistoryMatrixCells: previous.catalogs.allHistoryMatrixCells,
            allHistoryDays: previous.catalogs.allHistoryDays,
            allHistoryTimestampedTurnCount: previous.catalogs.allHistoryTimestampedTurnCount
        )
        let nextState = IncrementalIndexState(
            pricingCatalog: prevState.pricingCatalog,
            sourceTurns: prevState.sourceTurns,
            modelCache: prevState.modelCache,
            dayKeyCache: prevState.dayKeyCache,
            slotLookups: slotBuilder.exportLookupMaps(),
            conversationResolver: resolver,
            sharedGenCounts: prevState.sharedGenCounts,
            familyAnchors: prevState.familyAnchors,
            tierAnchors: prevState.tierAnchors,
            familyBounds: prevState.familyBounds,
            tierBounds: prevState.tierBounds
        )
        return UsagePreparedIndex(
            records: previous.records,
            recordIndexByKey: previous.recordIndexByKey,
            rows: newRows,
            catalogs: catalogs,
            preparedPricingByFamilyID: previous.preparedPricingByFamilyID,
            conversationMetadata: conversationMetadata,
            incrementalState: nextState
        )
    }

    private static func mergingEpochHours(
        _ existing: [EpochHourRecord],
        adding deltaPairs: [PreparedRecordPair]
    ) -> [EpochHourRecord] {
        var epochHours = existing
        for pair in deltaPairs where pair.row.hasTimestamp {
            let hourIdx = pair.row.hourEpochIndex
            var low = 0
            var high = epochHours.count
            while low < high {
                let mid = low + (high - low) / 2
                if epochHours[mid].hourEpochIndex < hourIdx {
                    low = mid + 1
                } else {
                    high = mid
                }
            }
            if low < epochHours.count && epochHours[low].hourEpochIndex == hourIdx {
                epochHours[low].requestCount += 1
                epochHours[low].totalTokens = UsageTokenLimits.saturatingAdd(epochHours[low].totalTokens, pair.row.totalTokens)
                if pair.row.isPriced {
                    epochHours[low].pricedRequestCount += 1
                    if let rare = pair.rareDecimals {
                        epochHours[low].totalCostUSD.addExact(rare.totalUSD)
                    } else {
                        epochHours[low].totalCostUSD.addPico(pair.row.totalCostPico)
                    }
                } else {
                    epochHours[low].unpricedRequestCount += 1
                }
            } else {
                var costSum = FastDecimalSum()
                if pair.row.isPriced {
                    if let rare = pair.rareDecimals {
                        costSum.addExact(rare.totalUSD)
                    } else {
                        costSum.addPico(pair.row.totalCostPico)
                    }
                }
                epochHours.insert(
                    EpochHourRecord(
                        hourEpochIndex: hourIdx,
                        requestCount: 1,
                        pricedRequestCount: pair.row.isPriced ? 1 : 0,
                        unpricedRequestCount: pair.row.isPriced ? 0 : 1,
                        totalTokens: pair.row.totalTokens,
                        totalCostUSD: costSum
                    ),
                    at: low
                )
            }
        }
        return epochHours
    }

    private static func rebuildEpochHours(
        rows: [PreparedTurnRow],
        rareDecimalsByRecordIndex: [Int: RareTurnDecimals]
    ) -> [EpochHourRecord] {
        var byHour: [Int64: EpochHourRecord] = [:]
        for idx in rows.indices {
            let row = rows[idx]
            guard row.hasTimestamp else { continue }
            let hourIdx = row.hourEpochIndex
            if var existing = byHour[hourIdx] {
                existing.requestCount += 1
                existing.totalTokens = UsageTokenLimits.saturatingAdd(existing.totalTokens, row.totalTokens)
                if row.isPriced {
                    existing.pricedRequestCount += 1
                    if row.hasRareDecimalFallback, let rare = rareDecimalsByRecordIndex[idx] {
                        existing.totalCostUSD.addExact(rare.totalUSD)
                    } else {
                        existing.totalCostUSD.addPico(row.totalCostPico)
                    }
                } else {
                    existing.unpricedRequestCount += 1
                }
                byHour[hourIdx] = existing
            } else {
                var costSum = FastDecimalSum()
                if row.isPriced {
                    if row.hasRareDecimalFallback, let rare = rareDecimalsByRecordIndex[idx] {
                        costSum.addExact(rare.totalUSD)
                    } else {
                        costSum.addPico(row.totalCostPico)
                    }
                }
                byHour[hourIdx] = EpochHourRecord(
                    hourEpochIndex: hourIdx,
                    requestCount: 1,
                    pricedRequestCount: row.isPriced ? 1 : 0,
                    unpricedRequestCount: row.isPriced ? 0 : 1,
                    totalTokens: row.totalTokens,
                    totalCostUSD: costSum
                )
            }
        }
        return byHour.values.sorted { $0.hourEpochIndex < $1.hourEpochIndex }
    }

    private static func rebuildHistoricalRhythmCatalog(
        rows: [PreparedTurnRow],
        days: [DaySlotInfo],
        rareDecimalsByRecordIndex: [Int: RareTurnDecimals]
    ) -> (matrixCells: [MatrixCellAccumulator], days: [HistoricalDayRecord], timestampedCount: Int) {
        var matrixCells = [MatrixCellAccumulator](repeating: MatrixCellAccumulator(), count: 168)
        var dayLocalMap = [Int](repeating: -1, count: days.count)
        var historyDays: [HistoricalDayRecord] = []
        historyDays.reserveCapacity(min(days.count, 256))
        var timestampedCount = 0

        for idx in rows.indices {
            let row = rows[idx]
            guard row.hasTimestamp else { continue }
            timestampedCount += 1
            let rare: RareTurnDecimals? = row.hasRareDecimalFallback ? rareDecimalsByRecordIndex[idx] : nil
            if row.localWeekdayMon0 < 7 && row.localHour < 24 {
                matrixCells[Int(row.localWeekdayMon0) * 24 + Int(row.localHour)].appendRow(row, rare: rare)
            }
            let dSlot = Int(row.daySlot)
            if dSlot >= 0 && dSlot < days.count {
                var localIdx = dayLocalMap[dSlot]
                if localIdx < 0 {
                    localIdx = historyDays.count
                    dayLocalMap[dSlot] = localIdx
                    let info = days[dSlot]
                    historyDays.append(
                        HistoricalDayRecord(
                            dayKey: info.dayKey,
                            dayStart: info.dayStart,
                            civilDayNumber: info.civilDayNumber,
                            requestCount: 0,
                            pricedRequestCount: 0,
                            unpricedRequestCount: 0,
                            totalTokens: 0,
                            totalCostUSD: FastDecimalSum()
                        )
                    )
                }
                historyDays[localIdx].requestCount += 1
                historyDays[localIdx].totalTokens = UsageTokenLimits.saturatingAdd(historyDays[localIdx].totalTokens, row.totalTokens)
                if row.isPriced {
                    historyDays[localIdx].pricedRequestCount += 1
                    if let rare {
                        historyDays[localIdx].totalCostUSD.addExact(rare.totalUSD)
                    } else {
                        historyDays[localIdx].totalCostUSD.addPico(row.totalCostPico)
                    }
                } else {
                    historyDays[localIdx].unpricedRequestCount += 1
                }
            }
        }
        historyDays.sort { $0.civilDayNumber < $1.civilDayNumber }
        return (matrixCells, historyDays, timestampedCount)
    }

    /// Aggregates raw usage turns against the active `PricingCatalog` and `UsageTimeRange`.
    /// Pure, side-effect-free, and permutation-invariant.
    public static func aggregate(
        turns: [RawUsageTurn],
        catalog: PricingCatalog,
        timeRange: UsageTimeRange,
        now: Date = Date(),
        calendar: Calendar = .current,
        conversationMetadata: [String: UsageConversationMetadata] = [:]
    ) -> UsageAggregateSnapshot {
        let resolver = ConversationTreeResolver(metadata: conversationMetadata)
        let metadataAvailability = UsageMetadataAvailability.from(summaryCount: conversationMetadata.count)
        let cutoff = timeRange.cutoffDate(relativeTo: now)
        let prepared = buildPreparedPairsAndOrder(
            turns: turns,
            catalog: catalog,
            cutoff: cutoff,
            calendar: calendar,
            assumeDeduplicated: false,
            conversationResolver: resolver,
            captureIncrementalState: false
        )

        let (burnRate, burnDetail) = computeRolling5hBurnRateWithDetail(now: now, epochHours: prepared.epochHours)
        let windowBounds = WindowBoundsInfo.from(cutoffDate: cutoff, now: now, calendar: calendar)
        let historicalRhythm = buildHistoricalRhythm(
            matrixCells: prepared.allHistoryMatrixCells,
            days: prepared.allHistoryDays,
            timestampedTurnCount: prepared.allHistoryTimestampedTurnCount,
            windowBounds: windowBounds,
            referenceNow: now,
            calendar: calendar
        )

        guard !prepared.order.isEmpty else {
            return UsageAggregateSnapshot.empty(
                timeRange: timeRange,
                generatedAt: now,
                calendar: calendar,
                rolling5hBurnRate: burnRate,
                rolling5hBurnRateDetail: burnDetail,
                historicalRhythm: historicalRhythm,
                metadataAvailability: metadataAvailability
            )
        }

        var requestRecords: [UsageRequestRecord] = []
        var rareDecimalsByRecordIndex: [Int: RareTurnDecimals] = [:]
        requestRecords.reserveCapacity(prepared.order.count)
        for (outIdx, key) in prepared.order.enumerated() {
            let item = prepared.pairs[key.index]
            requestRecords.append(item.record)
            if let rare = item.rareDecimals {
                rareDecimalsByRecordIndex[outIdx] = rare
            }
        }

        let catalogs = prepared.slotBuilder.finalize(
            calendar: calendar,
            epochHours: prepared.epochHours,
            metadataAvailability: metadataAvailability,
            rareDecimalsByRecordIndex: rareDecimalsByRecordIndex,
            allHistoryMatrixCells: prepared.allHistoryMatrixCells,
            allHistoryDays: prepared.allHistoryDays,
            allHistoryTimestampedTurnCount: prepared.allHistoryTimestampedTurnCount
        )
        var state = AggregationState(
            includeHourlyBuckets: timeRange == .day24h,
            catalogs: catalogs
        )
        for (outIdx, key) in prepared.order.enumerated() {
            state.append(recordIndex: outIdx, row: prepared.pairs[key.index].row)
        }

        let paddingWindow = TrendPaddingWindow.forTimeRange(timeRange, cutoffDate: cutoff, now: now)
        return state.finalize(
            timeRange: timeRange,
            cutoffDate: cutoff,
            trendPaddingWindow: paddingWindow,
            now: now,
            requests: requestRecords,
            precomputedBurnRate: burnRate,
            precomputedBurnRateDetail: burnDetail,
            precomputedHistoricalRhythm: historicalRhythm
        )
    }

    /// Aggregates raw usage turns against the active `PricingCatalog` and `UsageTimeWindowSelection` (preset or custom civil range).
    public static func aggregate(
        turns: [RawUsageTurn],
        catalog: PricingCatalog,
        selection: UsageTimeWindowSelection,
        now: Date = Date(),
        calendar: Calendar = .current,
        conversationMetadata: [String: UsageConversationMetadata] = [:]
    ) -> UsageAggregateSnapshot {
        let resolver = ConversationTreeResolver(metadata: conversationMetadata)
        let metadataAvailability = UsageMetadataAvailability.from(summaryCount: conversationMetadata.count)
        let mappedRange = selection.equivalentTimeRange
        let cutoff: Date?
        let windowEndExclusive: Date?
        let paddingWindow: TrendPaddingWindow?
        let windowBounds: WindowBoundsInfo
        let includeHourly: Bool

        switch selection {
        case .preset(let preset):
            cutoff = preset.cutoffDate(relativeTo: now, calendar: calendar)
            windowEndExclusive = nil
            includeHourly = preset.isHourlyChart
            paddingWindow = TrendPaddingWindow.forPreset(preset, cutoffDate: cutoff, now: now, calendar: calendar)
            windowBounds = WindowBoundsInfo.from(cutoffDate: cutoff, now: now, calendar: calendar)
        case .custom(let customRange):
            let interval = customRange.dateInterval(calendar: calendar)
            cutoff = interval?.start ?? Date.distantFuture
            windowEndExclusive = interval?.end ?? Date.distantFuture
            includeHourly = customRange.usesHourlyTrend
            paddingWindow = TrendPaddingWindow.forCustomRange(customRange, now: now, calendar: calendar)
            windowBounds = WindowBoundsInfo.from(interval: interval, calendar: calendar)
        }

        let prepared = buildPreparedPairsAndOrder(
            turns: turns,
            catalog: catalog,
            cutoff: cutoff,
            windowEndExclusive: windowEndExclusive,
            calendar: calendar,
            assumeDeduplicated: false,
            conversationResolver: resolver,
            captureIncrementalState: false
        )

        let (burnRate, burnDetail) = computeRolling5hBurnRateWithDetail(now: now, epochHours: prepared.epochHours)
        let historicalRhythm = buildHistoricalRhythm(
            matrixCells: prepared.allHistoryMatrixCells,
            days: prepared.allHistoryDays,
            timestampedTurnCount: prepared.allHistoryTimestampedTurnCount,
            windowBounds: windowBounds,
            referenceNow: now,
            calendar: calendar
        )

        guard !prepared.order.isEmpty else {
            return UsageAggregateSnapshot.empty(
                timeRange: mappedRange,
                generatedAt: now,
                calendar: calendar,
                rolling5hBurnRate: burnRate,
                rolling5hBurnRateDetail: burnDetail,
                historicalRhythm: historicalRhythm,
                metadataAvailability: metadataAvailability
            )
        }

        var requestRecords: [UsageRequestRecord] = []
        var rareDecimalsByRecordIndex: [Int: RareTurnDecimals] = [:]
        requestRecords.reserveCapacity(prepared.order.count)
        for (outIdx, key) in prepared.order.enumerated() {
            let item = prepared.pairs[key.index]
            requestRecords.append(item.record)
            if let rare = item.rareDecimals {
                rareDecimalsByRecordIndex[outIdx] = rare
            }
        }

        let catalogs = prepared.slotBuilder.finalize(
            calendar: calendar,
            epochHours: prepared.epochHours,
            metadataAvailability: metadataAvailability,
            rareDecimalsByRecordIndex: rareDecimalsByRecordIndex,
            allHistoryMatrixCells: prepared.allHistoryMatrixCells,
            allHistoryDays: prepared.allHistoryDays,
            allHistoryTimestampedTurnCount: prepared.allHistoryTimestampedTurnCount
        )
        var state = AggregationState(
            includeHourlyBuckets: includeHourly,
            catalogs: catalogs
        )
        for (outIdx, key) in prepared.order.enumerated() {
            state.append(recordIndex: outIdx, row: prepared.pairs[key.index].row)
        }

        return state.finalize(
            timeRange: mappedRange,
            cutoffDate: cutoff,
            windowEndExclusive: windowEndExclusive,
            trendPaddingWindow: paddingWindow,
            now: now,
            requests: requestRecords,
            precomputedBurnRate: burnRate,
            precomputedBurnRateDetail: burnDetail,
            precomputedHistoricalRhythm: historicalRhythm
        )
    }

    internal struct RareTurnDecimals: Sendable {
        let totalUSD: Decimal
        let inputUSD: Decimal
        let outputUSD: Decimal
        let cacheReadUSD: Decimal
        let cacheWriteUSD: Decimal
        let cacheNetSavingsUSD: Decimal
        let longContextSurchargeUSD: Decimal
    }

    internal struct ModelSlotInfo: Sendable {
        let canonicalFamilyID: String
        let defaultDisplayName: String
        let defaultProviderID: String?
        let supportsCaching: Bool
    }

    internal struct DaySlotInfo: Sendable {
        let dayKey: String
        let dayStart: Date
        let civilDayNumber: Int64
    }

    internal struct EpochHourRecord: Sendable {
        let hourEpochIndex: Int64
        var requestCount: Int
        var pricedRequestCount: Int
        var unpricedRequestCount: Int
        var totalTokens: Int64
        var totalCostUSD: FastDecimalSum
    }

    internal struct HistoricalDayRecord: Sendable {
        let dayKey: String
        let dayStart: Date
        let civilDayNumber: Int64
        var requestCount: Int
        var pricedRequestCount: Int
        var unpricedRequestCount: Int
        var totalTokens: Int64
        var totalCostUSD: FastDecimalSum
    }

    internal struct HourSlotInfo: Sendable {
        let hourKey: String
        let hourStart: Date
        let hourOfDay: Int
    }

    internal struct WorkspaceSlotInfo: Sendable {
        let workspaceID: String
        let displayName: String
        let canonicalPath: String?
        let isUnassigned: Bool
    }

    internal struct SessionSlotInfo: Sendable {
        let rootConversationID: String
        let title: String
        let workspaceSlot: Int32
        let metaClientSurface: UsageClientSurface
    }

    internal struct SubagentSlotInfo: Sendable {
        let conversationID: String
        let agentName: String
        let nestingDepth: Int
        let sessionSlot: Int32
    }

    internal struct BaseWeekdayHourPairs: Sendable {
        let cells: [UsageWeekdayHourPairCell]
        let peakPairID: String?
        let maxPairTokens: Int64
        let maxPairCostUSD: Decimal

        static let empty = UsageAggregator.buildBaseWeekdayHourPairs(
            matrixCells: [MatrixCellAccumulator](repeating: MatrixCellAccumulator(), count: 168)
        )
    }

    /// Immutable dense integer slot catalogs built once per `UsagePreparedIndex`, enabling
    /// O(1) flat-array indexing with zero `String` hashing or `Dictionary` lookups during aggregation.
    internal struct SlotCatalogs: Sendable {
        let models: [ModelSlotInfo]
        let days: [DaySlotInfo]
        let hours: [HourSlotInfo]
        let workspaces: [WorkspaceSlotInfo]
        let sessions: [SessionSlotInfo]
        let subagents: [SubagentSlotInfo]
        let displayNames: [String]
        let providerIDs: [String]
        let calendar: Calendar
        let epochHours: [EpochHourRecord]
        let metadataAvailability: UsageMetadataAvailability
        let rareDecimalsByRecordIndex: [Int: RareTurnDecimals]
        let allHistoryMatrixCells: [MatrixCellAccumulator]
        let allHistoryDays: [HistoricalDayRecord]
        let allHistoryTimestampedTurnCount: Int
        let baseWeekdayHourPairs: BaseWeekdayHourPairs

        static let empty = SlotCatalogs(
            models: [],
            days: [],
            hours: [],
            workspaces: [],
            sessions: [],
            subagents: [],
            displayNames: [],
            providerIDs: [],
            calendar: .current,
            epochHours: [],
            metadataAvailability: .unavailable,
            rareDecimalsByRecordIndex: [:],
            allHistoryMatrixCells: [MatrixCellAccumulator](repeating: MatrixCellAccumulator(), count: 168),
            allHistoryDays: [],
            allHistoryTimestampedTurnCount: 0,
            baseWeekdayHourPairs: .empty
        )
    }

    internal struct SlotCatalogLookupMaps: Sendable {
        let modelSlotByFamilyID: [String: Int32]
        let daySlotByKey: [String: Int32]
        let hourSlotByKey: [String: Int32]
        let workspaceSlotByID: [String: Int32]
        let sessionSlotByRootID: [String: Int32]
        let subagentSlotByConvID: [String: Int32]
        let displayNameSlotByString: [String: Int32]
        let providerSlotByString: [String: Int32]
    }

    internal enum SharedGenerationKey: Hashable, Sendable {
        case byGenIndex(conversationID: String, generationIndex: Int)
        case byResponseID(conversationID: String, responseID: String)
    }

    internal struct TimedRateSample: Sendable {
        let timestampRef: Double
        let rate: Double
    }

    internal struct AnchorPoolState: Sendable {
        var tier1: [TimedRateSample] = []
        var tier2: [TimedRateSample] = []
        var tier3: [TimedRateSample] = []

        @inline(__always)
        mutating func append(
            timestampRef: Double,
            rate: Double,
            output: Int64,
            streamingMs: Int64
        ) {
            let sample = TimedRateSample(timestampRef: timestampRef, rate: rate)
            if output >= UsageAggregator.adaptiveEnvelopeTier1MinOutputTokens
                && streamingMs >= UsageAggregator.adaptiveEnvelopeTier1MinStreamingMs {
                tier1.append(sample)
            } else if output >= UsageAggregator.adaptiveEnvelopeTier2MinOutputTokens
                && streamingMs >= UsageAggregator.adaptiveEnvelopeTier2MinStreamingMs {
                if tier1.count < UsageAggregator.adaptiveEnvelopeMinAnchorSamples {
                    tier2.append(sample)
                }
            } else if rate <= UsageAggregator.maximumPlausibleStepTokensPerSecond {
                if tier1.count + tier2.count < UsageAggregator.adaptiveEnvelopeMinAnchorSamples {
                    tier3.append(sample)
                }
            }
        }
    }

    internal struct CalibrationTierKey: Hashable, Sendable {
        let familyID: String
        let effortTier: UsageEffortTier
    }

    internal struct SpeedEnvelopeBounds: Equatable, Sendable {
        let lowerDecodeTPS: Double
        let upperDecodeTPS: Double

        static let coldStartDefault = SpeedEnvelopeBounds(
            lowerDecodeTPS: UsageAggregator.minimumPlausibleDecodeTPS,
            upperDecodeTPS: UsageAggregator.maximumPlausibleStepTokensPerSecond
        )
    }

    internal struct IncrementalIndexState: Sendable {
        let pricingCatalog: PricingCatalog
        let sourceTurns: [RawUsageTurn]
        let modelCache: [ModelLookupCacheKey: CachedModelResolution]
        let dayKeyCache: DayKeyCache
        let slotLookups: SlotCatalogLookupMaps
        let conversationResolver: ConversationTreeResolver
        let sharedGenCounts: [SharedGenerationKey: Int]
        let familyAnchors: [String: AnchorPoolState]
        let tierAnchors: [CalibrationTierKey: AnchorPoolState]
        let familyBounds: [String: SpeedEnvelopeBounds]
        let tierBounds: [CalibrationTierKey: SpeedEnvelopeBounds]
    }

    private struct SlotCatalogBuilder {
        var models: [ModelSlotInfo] = []
        var modelSlotByFamilyID: [String: Int32] = [:]

        var days: [DaySlotInfo] = []
        var daySlotByKey: [String: Int32] = [:]
        var lastDayKey: String = ""
        var lastDaySlot: Int32 = -1

        var hours: [HourSlotInfo] = []
        var hourSlotByKey: [String: Int32] = [:]
        var lastHourKey: String = ""
        var lastHourSlot: Int32 = -1

        var workspaces: [WorkspaceSlotInfo] = []
        var workspaceSlotByID: [String: Int32] = [:]

        var sessions: [SessionSlotInfo] = []
        var sessionSlotByRootID: [String: Int32] = [:]
        var lastRootID: String = ""
        var lastSessionSlot: Int32 = -1

        var subagents: [SubagentSlotInfo] = []
        var subagentSlotByConvID: [String: Int32] = [:]

        var displayNames: [String] = []
        var displayNameSlotByString: [String: Int32] = [:]

        var providerIDs: [String] = []
        var providerSlotByString: [String: Int32] = [:]

        init() {}

        init(
            from catalogs: SlotCatalogs,
            lookups: SlotCatalogLookupMaps,
            resetConversationSlots: Bool
        ) {
            self.models = catalogs.models
            self.modelSlotByFamilyID = lookups.modelSlotByFamilyID
            self.days = catalogs.days
            self.daySlotByKey = lookups.daySlotByKey
            self.hours = catalogs.hours
            self.hourSlotByKey = lookups.hourSlotByKey
            self.displayNames = catalogs.displayNames
            self.displayNameSlotByString = lookups.displayNameSlotByString
            self.providerIDs = catalogs.providerIDs
            self.providerSlotByString = lookups.providerSlotByString
            if !resetConversationSlots {
                self.workspaces = catalogs.workspaces
                self.workspaceSlotByID = lookups.workspaceSlotByID
                self.sessions = catalogs.sessions
                self.sessionSlotByRootID = lookups.sessionSlotByRootID
                self.subagents = catalogs.subagents
                self.subagentSlotByConvID = lookups.subagentSlotByConvID
            }
        }

        func exportLookupMaps() -> SlotCatalogLookupMaps {
            SlotCatalogLookupMaps(
                modelSlotByFamilyID: modelSlotByFamilyID,
                daySlotByKey: daySlotByKey,
                hourSlotByKey: hourSlotByKey,
                workspaceSlotByID: workspaceSlotByID,
                sessionSlotByRootID: sessionSlotByRootID,
                subagentSlotByConvID: subagentSlotByConvID,
                displayNameSlotByString: displayNameSlotByString,
                providerSlotByString: providerSlotByString
            )
        }

        mutating func internModel(
            familyID: String,
            defaultDisplayName: String,
            defaultProviderID: String?,
            supportsCaching: Bool
        ) -> Int32 {
            if let existing = modelSlotByFamilyID[familyID] {
                return existing
            }
            let slot = Int32(models.count)
            models.append(
                ModelSlotInfo(
                    canonicalFamilyID: familyID,
                    defaultDisplayName: defaultDisplayName,
                    defaultProviderID: defaultProviderID,
                    supportsCaching: supportsCaching
                )
            )
            modelSlotByFamilyID[familyID] = slot
            return slot
        }

        mutating func internDay(key: String, start: Date, civilDayNumber: Int64) -> Int32 {
            if lastDaySlot >= 0 && lastDayKey == key {
                return lastDaySlot
            }
            if let existing = daySlotByKey[key] {
                lastDayKey = key
                lastDaySlot = existing
                return existing
            }
            let slot = Int32(days.count)
            days.append(DaySlotInfo(dayKey: key, dayStart: start, civilDayNumber: civilDayNumber))
            daySlotByKey[key] = slot
            lastDayKey = key
            lastDaySlot = slot
            return slot
        }

        mutating func internHour(key: String, start: Date, hourOfDay: Int) -> Int32 {
            if lastHourSlot >= 0 && lastHourKey == key {
                return lastHourSlot
            }
            if let existing = hourSlotByKey[key] {
                lastHourKey = key
                lastHourSlot = existing
                return existing
            }
            let slot = Int32(hours.count)
            hours.append(HourSlotInfo(hourKey: key, hourStart: start, hourOfDay: hourOfDay))
            hourSlotByKey[key] = slot
            lastHourKey = key
            lastHourSlot = slot
            return slot
        }

        mutating func internWorkspace(
            id: String,
            displayName: String,
            canonicalPath: String?,
            isUnassigned: Bool
        ) -> Int32 {
            if let existing = workspaceSlotByID[id] {
                return existing
            }
            let slot = Int32(workspaces.count)
            workspaces.append(
                WorkspaceSlotInfo(
                    workspaceID: id,
                    displayName: displayName,
                    canonicalPath: canonicalPath,
                    isUnassigned: isUnassigned
                )
            )
            workspaceSlotByID[id] = slot
            return slot
        }

        mutating func internSession(
            rootConversationID: String,
            resolver: ConversationTreeResolver
        ) -> Int32 {
            if lastSessionSlot >= 0 && lastRootID == rootConversationID {
                return lastSessionSlot
            }
            if let existing = sessionSlotByRootID[rootConversationID] {
                lastRootID = rootConversationID
                lastSessionSlot = existing
                return existing
            }
            let staticInfo = resolver.staticRootInfo(for: rootConversationID)
            let wsSlot = internWorkspace(
                id: staticInfo.workspaceID,
                displayName: staticInfo.workspaceDisplayName,
                canonicalPath: staticInfo.workspaceCanonicalPath,
                isUnassigned: staticInfo.isUnassigned
            )
            let slot = Int32(sessions.count)
            sessions.append(
                SessionSlotInfo(
                    rootConversationID: rootConversationID,
                    title: staticInfo.title,
                    workspaceSlot: wsSlot,
                    metaClientSurface: staticInfo.metaClientSurface
                )
            )
            sessionSlotByRootID[rootConversationID] = slot
            lastRootID = rootConversationID
            lastSessionSlot = slot
            return slot
        }

        mutating func internSubagent(
            conversationID: String,
            agentName: String,
            nestingDepth: Int,
            sessionSlot: Int32
        ) -> Int32 {
            if let existing = subagentSlotByConvID[conversationID] {
                return existing
            }
            let slot = Int32(subagents.count)
            subagents.append(
                SubagentSlotInfo(
                    conversationID: conversationID,
                    agentName: agentName,
                    nestingDepth: nestingDepth,
                    sessionSlot: sessionSlot
                )
            )
            subagentSlotByConvID[conversationID] = slot
            return slot
        }

        mutating func internDisplayName(_ value: String) -> Int32 {
            if let existing = displayNameSlotByString[value] {
                return existing
            }
            let slot = Int32(displayNames.count)
            displayNames.append(value)
            displayNameSlotByString[value] = slot
            return slot
        }

        mutating func internProviderID(_ value: String) -> Int32 {
            if let existing = providerSlotByString[value] {
                return existing
            }
            let slot = Int32(providerIDs.count)
            providerIDs.append(value)
            providerSlotByString[value] = slot
            return slot
        }

        func finalize(
            calendar: Calendar,
            epochHours: [EpochHourRecord],
            metadataAvailability: UsageMetadataAvailability,
            rareDecimalsByRecordIndex: [Int: RareTurnDecimals],
            allHistoryMatrixCells: [MatrixCellAccumulator],
            allHistoryDays: [HistoricalDayRecord],
            allHistoryTimestampedTurnCount: Int
        ) -> SlotCatalogs {
            SlotCatalogs(
                models: models,
                days: days,
                hours: hours,
                workspaces: workspaces,
                sessions: sessions,
                subagents: subagents,
                displayNames: displayNames,
                providerIDs: providerIDs,
                calendar: calendar,
                epochHours: epochHours,
                metadataAvailability: metadataAvailability,
                rareDecimalsByRecordIndex: rareDecimalsByRecordIndex,
                allHistoryMatrixCells: allHistoryMatrixCells,
                allHistoryDays: allHistoryDays,
                allHistoryTimestampedTurnCount: allHistoryTimestampedTurnCount,
                baseWeekdayHourPairs: UsageAggregator.buildBaseWeekdayHourPairs(matrixCells: allHistoryMatrixCells)
            )
        }
    }

    private struct PreparedRecordPair {
        let record: UsageRequestRecord
        let row: PreparedTurnRow
        let rareDecimals: RareTurnDecimals?
        let sourceTurn: RawUsageTurn
    }

    private struct IncrementalBuildArtifacts {
        let modelCache: [ModelLookupCacheKey: CachedModelResolution]
        let dayKeyCache: DayKeyCache
        let sharedGenCounts: [SharedGenerationKey: Int]
        let familyAnchors: [String: AnchorPoolState]
        let tierAnchors: [CalibrationTierKey: AnchorPoolState]
        let familyBounds: [String: SpeedEnvelopeBounds]
        let tierBounds: [CalibrationTierKey: SpeedEnvelopeBounds]
    }

    private struct PreparedBatch {
        let pairs: [PreparedRecordPair]
        let order: [TimeIndexSortKey]
        let pricingByFamily: [String: PricingCatalog.PreparedModelPricing]
        let slotBuilder: SlotCatalogBuilder
        let epochHours: [EpochHourRecord]
        let allHistoryMatrixCells: [MatrixCellAccumulator]
        let allHistoryDays: [HistoricalDayRecord]
        let allHistoryTimestampedTurnCount: Int
        let incrementalArtifacts: IncrementalBuildArtifacts?
    }

    private struct TimeIndexSortKey {
        let timestamp: Double
        let index: Int
        let hasTimestamp: Bool
    }

    @inline(__always)
    private static func isRowOrderedBefore(
        lhsHasTimestamp: Bool,
        lhsTimestampRef: Double,
        lhsTurnKey: TurnKey,
        rhsHasTimestamp: Bool,
        rhsTimestampRef: Double,
        rhsTurnKey: TurnKey
    ) -> Bool {
        if lhsHasTimestamp != rhsHasTimestamp {
            return lhsHasTimestamp
        }
        if lhsHasTimestamp && lhsTimestampRef != rhsTimestampRef {
            return lhsTimestampRef > rhsTimestampRef
        }
        return lhsTurnKey > rhsTurnKey
    }

    @inline(__always)
    private static func sharedGenKey(for turn: RawUsageTurn) -> SharedGenerationKey? {
        guard turn.hasNativeTiming else { return nil }
        if let genIdx = turn.generationIndex {
            return .byGenIndex(conversationID: turn.conversationID, generationIndex: genIdx)
        }
        if let respID = turn.responseID, !respID.isEmpty {
            return .byResponseID(conversationID: turn.conversationID, responseID: respID)
        }
        return nil
    }

    @inline(__always)
    private static func appendAnchorIfEligible(
        turn: RawUsageTurn,
        familyID: String,
        effortTier: UsageEffortTier,
        sharedGenCounts: [SharedGenerationKey: Int],
        familyAnchors: inout [String: AnchorPoolState],
        tierAnchors: inout [CalibrationTierKey: AnchorPoolState]
    ) {
        guard !turn.isEmptyUsage, turn.hasNativeTiming else { return }
        if let key = sharedGenKey(for: turn), (sharedGenCounts[key] ?? 0) >= 2 {
            return
        }
        guard let streamingMs = turn.streamingMs,
              streamingMs >= adaptiveEnvelopeTier3MinStreamingMs,
              streamingMs <= maximumSingleStepStreamingMs else {
            return
        }
        let output = UsageTokenLimits.clampField(turn.outputTokens)
        guard output >= adaptiveEnvelopeTier3MinOutputTokens else { return }

        let rate = Double(output - 1) / (Double(streamingMs) / 1_000.0)
        guard rate.isFinite, rate >= minimumPlausibleDecodeTPS, rate <= absolutePhysicalMaxDecodeTPS else {
            return
        }

        let tsRef = turn.timestamp?.timeIntervalSinceReferenceDate ?? -.infinity
        familyAnchors[familyID, default: AnchorPoolState()].append(
            timestampRef: tsRef,
            rate: rate,
            output: output,
            streamingMs: streamingMs
        )
        let tierKey = CalibrationTierKey(familyID: familyID, effortTier: effortTier)
        tierAnchors[tierKey, default: AnchorPoolState()].append(
            timestampRef: tsRef,
            rate: rate,
            output: output,
            streamingMs: streamingMs
        )
    }

    private static func computeBounds(from state: AnchorPoolState) -> SpeedEnvelopeBounds? {
        computeBounds(tier1: state.tier1, tier2: state.tier2, tier3: state.tier3)
    }

    private static func computeBounds(
        tier1: [TimedRateSample],
        tier2: [TimedRateSample],
        tier3: [TimedRateSample]
    ) -> SpeedEnvelopeBounds? {
        var pool: [TimedRateSample]
        let minMultiplier: Double
        let sigmaFactor: Double
        let hardCeiling: Double

        if tier1.count >= adaptiveEnvelopeMinAnchorSamples {
            pool = tier1
            minMultiplier = adaptiveEnvelopeMinMultiplier
            sigmaFactor = adaptiveEnvelopeSigmaFactor
            hardCeiling = absolutePhysicalMaxDecodeTPS
        } else if tier1.count + tier2.count >= adaptiveEnvelopeMinAnchorSamples {
            pool = tier1 + tier2
            minMultiplier = adaptiveEnvelopeMinMultiplier
            sigmaFactor = adaptiveEnvelopeSigmaFactor
            hardCeiling = absolutePhysicalMaxDecodeTPS
        } else {
            let allCount = tier1.count + tier2.count + tier3.count
            guard allCount >= adaptiveEnvelopeMinAnchorSamples else { return nil }
            pool = tier1 + tier2 + tier3
            minMultiplier = adaptiveEnvelopeFallbackMinMultiplier
            sigmaFactor = adaptiveEnvelopeFallbackSigmaFactor
            hardCeiling = maximumPlausibleStepTokensPerSecond
        }

        // Rolling recent-K anchor window: immune to stale historical calibration after backend speedups.
        // Tie-break equal timestamps by rate descending so top-K selection is 100% permutation-invariant.
        if pool.count > adaptiveEnvelopeRollingWindowSize {
            pool.sort { lhs, rhs in
                if lhs.timestampRef != rhs.timestampRef {
                    return lhs.timestampRef > rhs.timestampRef
                }
                return lhs.rate > rhs.rate
            }
            pool.removeSubrange(adaptiveEnvelopeRollingWindowSize..<pool.count)
        }

        var rates: [Double] = []
        rates.reserveCapacity(pool.count)
        for item in pool {
            rates.append(item.rate)
        }
        guard let med = exactMedianInPlace(&rates), med > 0 else { return nil }
        for i in rates.indices {
            rates[i] = abs(rates[i] - med)
        }
        let mad = exactMedianInPlace(&rates) ?? 0.0
        let sigma = 1.4826 * mad
        let rawUpper = max(minMultiplier * med, med + sigmaFactor * sigma)
        let upper = min(hardCeiling, rawUpper)
        let lower = max(
            minimumPlausibleDecodeTPS,
            min(adaptiveEnvelopeLowerMultiplier * med, med - adaptiveEnvelopeLowerSigmaFactor * sigma)
        )
        guard upper.isFinite, upper > lower else { return nil }
        return SpeedEnvelopeBounds(lowerDecodeTPS: lower, upperDecodeTPS: upper)
    }

    private struct TurnSpeedEvaluation {
        let qualifiedE2EDurationMs: Int64?
        let stepE2ETPS: Double?
        let estSpeedExclusion: UsageSpeedExclusionReason?
        let qualifiedStreamingMs: Int64?
        let stepDecodeTPS: Double?
        let speedExclusion: UsageSpeedExclusionReason?
        let speedMeasurementKind: UsageSpeedMeasurementKind
    }

    private static func evaluateTurnSpeed(
        hasNativeTiming: Bool,
        output: Int64,
        validStreamingMs: Int64?,
        stepTotalDurationMs: Int64?,
        lowerDecodeTPS: Double,
        upperDecodeTPS: Double,
        isSharedGenerationTiming: Bool
    ) -> TurnSpeedEvaluation {
        // Strictly conserved end-to-end throughput: `N / ((ttftMs + streamingMs) / 1000)`.
        // Excluded when multiple steps share a single generation timer (`isSharedGenerationTiming`) so
        // aggregate E2E never double-counts shared `totalDurationMs` K times.
        let qualifiedE2EDurationMs: Int64?
        let stepE2ETPS: Double?
        let estSpeedExclusion: UsageSpeedExclusionReason?
        if !hasNativeTiming {
            qualifiedE2EDurationMs = nil
            stepE2ETPS = nil
            estSpeedExclusion = .noNativeTiming
        } else if isSharedGenerationTiming {
            qualifiedE2EDurationMs = nil
            stepE2ETPS = nil
            estSpeedExclusion = .sharedGenerationTiming
        } else if output < 1 {
            qualifiedE2EDurationMs = nil
            stepE2ETPS = nil
            estSpeedExclusion = .tooFewOutputTokens
        } else if let totalMs = stepTotalDurationMs, totalMs > 0 {
            let candidateE2E = Double(output) / (Double(totalMs) / 1_000.0)
            if candidateE2E.isFinite && candidateE2E > 0 {
                qualifiedE2EDurationMs = totalMs
                stepE2ETPS = candidateE2E
                estSpeedExclusion = nil
            } else {
                qualifiedE2EDurationMs = nil
                stepE2ETPS = nil
                estSpeedExclusion = .missingTimingComponent
            }
        } else {
            qualifiedE2EDurationMs = nil
            stepE2ETPS = nil
            estSpeedExclusion = .missingTimingComponent
        }

        // H-PATE v2 pure streaming decode speed: `(N - 1) / (streamingMs / 1000)` within [lowerDecodeTPS, upperDecodeTPS].
        let qualifiedStreamingMs: Int64?
        let stepDecodeTPS: Double?
        let speedExclusion: UsageSpeedExclusionReason?

        if !hasNativeTiming {
            qualifiedStreamingMs = nil
            stepDecodeTPS = nil
            speedExclusion = .noNativeTiming
        } else if isSharedGenerationTiming {
            qualifiedStreamingMs = nil
            stepDecodeTPS = nil
            speedExclusion = .sharedGenerationTiming
        } else if output < minimumSpeedOutputTokens {
            qualifiedStreamingMs = nil
            stepDecodeTPS = nil
            speedExclusion = .tooFewOutputTokens
        } else if let streamingMs = validStreamingMs {
            if streamingMs > maximumSingleStepStreamingMs {
                qualifiedStreamingMs = nil
                stepDecodeTPS = nil
                speedExclusion = .stalledDuration
            } else if streamingMs >= minimumSpeedStreamingMs {
                let decodeSteps = output - 1
                let candidateTPS = Double(decodeSteps) / (Double(streamingMs) / 1_000.0)
                if !candidateTPS.isFinite || candidateTPS <= 0 {
                    qualifiedStreamingMs = nil
                    stepDecodeTPS = nil
                    speedExclusion = .missingTimingComponent
                } else if candidateTPS < lowerDecodeTPS {
                    qualifiedStreamingMs = nil
                    stepDecodeTPS = nil
                    speedExclusion = .stalledDuration
                } else if candidateTPS <= upperDecodeTPS {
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
        } else {
            qualifiedStreamingMs = nil
            stepDecodeTPS = nil
            speedExclusion = .missingTimingComponent
        }

        let speedMeasurementKind: UsageSpeedMeasurementKind = {
            if stepDecodeTPS != nil {
                return .exactDecode
            }
            if stepE2ETPS != nil {
                return .bufferedE2E
            }
            return .unmeasured
        }()

        return TurnSpeedEvaluation(
            qualifiedE2EDurationMs: qualifiedE2EDurationMs,
            stepE2ETPS: stepE2ETPS,
            estSpeedExclusion: estSpeedExclusion,
            qualifiedStreamingMs: qualifiedStreamingMs,
            stepDecodeTPS: stepDecodeTPS,
            speedExclusion: speedExclusion,
            speedMeasurementKind: speedMeasurementKind
        )
    }

    private static func updatingSpeed(
        on record: UsageRequestRecord,
        with eval: TurnSpeedEvaluation
    ) -> UsageRequestRecord {
        UsageRequestRecord(
            turnKey: record.turnKey,
            timestamp: record.timestamp,
            canonicalFamilyID: record.canonicalFamilyID,
            displayName: record.displayName,
            rawModelID: record.rawModelID,
            displayModelID: record.displayModelID,
            inputTokens: record.inputTokens,
            outputTokens: record.outputTokens,
            thinkingTokens: record.thinkingTokens,
            cacheReadTokens: record.cacheReadTokens,
            cacheWrite5mTokens: record.cacheWrite5mTokens,
            cacheWrite1hTokens: record.cacheWrite1hTokens,
            totalPromptTokens: record.totalPromptTokens,
            totalTokens: record.totalTokens,
            cacheHitRate: record.cacheHitRate,
            ttftMs: record.ttftMs,
            streamingMs: record.streamingMs,
            totalDurationMs: record.totalDurationMs,
            decodeTokensPerSecond: eval.stepDecodeTPS,
            e2eTokensPerSecond: eval.stepE2ETPS,
            estimatedTokensPerSecond: eval.stepE2ETPS,
            estimatedSpeedExclusionReason: eval.estSpeedExclusion,
            speedExclusionReason: eval.speedExclusion,
            speedMeasurementKind: eval.speedMeasurementKind,
            costBreakdown: record.costBreakdown,
            source: record.source,
            responseID: record.responseID,
            clientSurface: record.clientSurface,
            effortTier: record.effortTier
        )
    }

    private static func buildPreparedPairsAndOrder(
        turns: [RawUsageTurn],
        catalog: PricingCatalog,
        cutoff: Date?,
        windowEndExclusive: Date? = nil,
        calendar: Calendar,
        assumeDeduplicated: Bool,
        conversationResolver: ConversationTreeResolver,
        captureIncrementalState: Bool
    ) -> PreparedBatch {
        guard !turns.isEmpty else {
            return PreparedBatch(
                pairs: [],
                order: [],
                pricingByFamily: [:],
                slotBuilder: SlotCatalogBuilder(),
                epochHours: [],
                allHistoryMatrixCells: [MatrixCellAccumulator](repeating: MatrixCellAccumulator(), count: 168),
                allHistoryDays: [],
                allHistoryTimestampedTurnCount: 0,
                incrementalArtifacts: nil
            )
        }

        var modelCache: [ModelLookupCacheKey: CachedModelResolution] = [:]
        var dayKeyCache = DayKeyCache(calendar: calendar)
        var slotBuilder = SlotCatalogBuilder()
        var epochHoursByIndex: [Int64: EpochHourRecord] = [:]
        var allHistoryMatrixCells = [MatrixCellAccumulator](repeating: MatrixCellAccumulator(), count: 168)
        var allHistoryDaysByCivil: [Int64: HistoricalDayRecord] = [:]
        var allHistoryTimestampedTurnCount = 0
        var pairs: [PreparedRecordPair] = []
        var order: [TimeIndexSortKey] = []

        // Deduplicate once upfront so H-PATE calibration and shared-generation detection operate on the
        // exact same canonical turn set across all time ranges (bit-identical between `prepareIndex` and `aggregate`).
        let canonicalTurns: [RawUsageTurn]
        if assumeDeduplicated {
            canonicalTurns = turns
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
            canonicalTurns = Array(byKey.values)
        }

        // H-PATE v2 Pass 1a: Conversation-scoped shared-generation detection.
        // Primary key: `(conversationID, generationIndex)` (exact SQLite join key, immune to `responseID == nil`).
        // Fallback key: `(conversationID, responseID)` (prevents cross-conversation false collisions).
        var sharedGenCounts: [SharedGenerationKey: Int] = [:]
        var hasSeenNativeTiming = false
        for turn in canonicalTurns {
            guard !turn.isEmptyUsage, let key = sharedGenKey(for: turn) else { continue }
            if !hasSeenNativeTiming {
                hasSeenNativeTiming = true
                sharedGenCounts.reserveCapacity(min(canonicalTurns.count, 4_096))
            }
            sharedGenCounts[key, default: 0] += 1
        }
        var sharedGenerationKeys: Set<SharedGenerationKey> = []
        for (key, count) in sharedGenCounts where count >= 2 {
            sharedGenerationKeys.insert(key)
        }

        // H-PATE v2 Pass 1b: Zero-CoW reference-backed calibration per `(familyID, effortTier)` with family fallback.
        // Uses mutually exclusive tier buckets (zero 3x duplication) and rolling recent-K window (Time-Drift immune).
        final class AnchorCollector {
            var tier1: [TimedRateSample] = []
            var tier2: [TimedRateSample] = []
            var tier3: [TimedRateSample] = []

            @inline(__always)
            func append(
                timestampRef: Double,
                rate: Double,
                output: Int64,
                streamingMs: Int64
            ) {
                let sample = TimedRateSample(timestampRef: timestampRef, rate: rate)
                if output >= UsageAggregator.adaptiveEnvelopeTier1MinOutputTokens
                    && streamingMs >= UsageAggregator.adaptiveEnvelopeTier1MinStreamingMs {
                    tier1.append(sample)
                } else if output >= UsageAggregator.adaptiveEnvelopeTier2MinOutputTokens
                    && streamingMs >= UsageAggregator.adaptiveEnvelopeTier2MinStreamingMs {
                    if tier1.count < UsageAggregator.adaptiveEnvelopeMinAnchorSamples {
                        tier2.append(sample)
                    }
                } else if rate <= UsageAggregator.maximumPlausibleStepTokensPerSecond {
                    if tier1.count + tier2.count < UsageAggregator.adaptiveEnvelopeMinAnchorSamples {
                        tier3.append(sample)
                    }
                }
            }
        }

        var tierCollectors: [CalibrationTierKey: AnchorCollector] = [:]
        var familyCollectors: [String: AnchorCollector] = [:]

        for turn in canonicalTurns {
            guard !turn.isEmptyUsage, turn.hasNativeTiming else { continue }
            if let key = sharedGenKey(for: turn), sharedGenerationKeys.contains(key) {
                continue
            }
            guard let streamingMs = turn.streamingMs,
                  streamingMs >= adaptiveEnvelopeTier3MinStreamingMs,
                  streamingMs <= maximumSingleStepStreamingMs else {
                continue
            }
            let output = UsageTokenLimits.clampField(turn.outputTokens)
            guard output >= adaptiveEnvelopeTier3MinOutputTokens else { continue }

            let rate = Double(output - 1) / (Double(streamingMs) / 1_000.0)
            guard rate.isFinite, rate >= minimumPlausibleDecodeTPS, rate <= absolutePhysicalMaxDecodeTPS else {
                continue
            }

            let resolution = resolveCachedModel(
                rawModelID: turn.rawModelID,
                displayLabel: turn.displayLabel,
                catalog: catalog,
                modelCache: &modelCache
            )
            let familyID = resolution.normalized.canonicalFamilyID
            let tsRef = turn.timestamp?.timeIntervalSinceReferenceDate ?? -.infinity

            let famCollector: AnchorCollector
            if let existing = familyCollectors[familyID] {
                famCollector = existing
            } else {
                let created = AnchorCollector()
                familyCollectors[familyID] = created
                famCollector = created
            }
            famCollector.append(timestampRef: tsRef, rate: rate, output: output, streamingMs: streamingMs)

            let tierKey = CalibrationTierKey(familyID: familyID, effortTier: resolution.effortTier)
            let tCollector: AnchorCollector
            if let existing = tierCollectors[tierKey] {
                tCollector = existing
            } else {
                let created = AnchorCollector()
                tierCollectors[tierKey] = created
                tCollector = created
            }
            tCollector.append(timestampRef: tsRef, rate: rate, output: output, streamingMs: streamingMs)
        }

        var familyBounds: [String: SpeedEnvelopeBounds] = [:]
        familyBounds.reserveCapacity(familyCollectors.count)
        for (familyID, collector) in familyCollectors {
            if let bounds = computeBounds(tier1: collector.tier1, tier2: collector.tier2, tier3: collector.tier3) {
                familyBounds[familyID] = bounds
            }
        }
        var tierBounds: [CalibrationTierKey: SpeedEnvelopeBounds] = [:]
        tierBounds.reserveCapacity(tierCollectors.count)
        for (tierKey, collector) in tierCollectors {
            if let bounds = computeBounds(tier1: collector.tier1, tier2: collector.tier2, tier3: collector.tier3) {
                tierBounds[tierKey] = bounds
            }
        }

        @inline(__always)
        func recordOutOfWindowTimestampedTurn(_ turn: RawUsageTurn, ts: Date) {
            let resolution = resolveCachedModel(
                rawModelID: turn.rawModelID,
                displayLabel: turn.displayLabel,
                catalog: catalog,
                modelCache: &modelCache
            )
            let input = UsageTokenLimits.clampField(turn.inputTokens)
            let output = UsageTokenLimits.clampField(turn.outputTokens)
            let cacheRead = UsageTokenLimits.clampField(turn.cacheReadTokens)
            let cacheWrite5m = UsageTokenLimits.clampField(turn.cacheWriteTokens)
            let cacheWrite1h = UsageTokenLimits.clampField(turn.cacheWrite1hTokens)
            let turnCacheWrite = UsageTokenLimits.saturatingAdd(cacheWrite5m, cacheWrite1h)
            let turnPromptA = UsageTokenLimits.saturatingAdd(input, cacheRead)
            let turnPrompt = UsageTokenLimits.saturatingAdd(turnPromptA, turnCacheWrite)
            let turnTotal = UsageTokenLimits.saturatingAdd(turnPrompt, output)

            let pricingOutcome = resolution.preparedPricing?.resolveOutcome(at: ts)
            let costTotalUSD: Decimal? = pricingOutcome.flatMap { outcome in
                computeTurnCost(
                    input: input,
                    output: output,
                    cacheRead: cacheRead,
                    cacheWrite5m: cacheWrite5m,
                    cacheWrite1h: cacheWrite1h,
                    totalPrompt: turnPrompt,
                    preparedOutcome: outcome
                ).breakdown.totalUSD
            }
            let isPriced = costTotalUSD != nil
            let totalCostPico: Int64? = costTotalUSD.flatMap(exactPicodollars(from:))

            let hourIdx = UsageAggregator.epochHourIndex(for: ts)
            if var existing = epochHoursByIndex[hourIdx] {
                existing.requestCount += 1
                existing.totalTokens = UsageTokenLimits.saturatingAdd(existing.totalTokens, turnTotal)
                if isPriced, let costDec = costTotalUSD {
                    existing.pricedRequestCount += 1
                    existing.totalCostUSD.add(pico: totalCostPico, exact: costDec)
                } else {
                    existing.unpricedRequestCount += 1
                }
                epochHoursByIndex[hourIdx] = existing
            } else {
                var costSum = FastDecimalSum()
                if isPriced, let costDec = costTotalUSD {
                    costSum.add(pico: totalCostPico, exact: costDec)
                }
                epochHoursByIndex[hourIdx] = EpochHourRecord(
                    hourEpochIndex: hourIdx,
                    requestCount: 1,
                    pricedRequestCount: isPriced ? 1 : 0,
                    unpricedRequestCount: isPriced ? 0 : 1,
                    totalTokens: turnTotal,
                    totalCostUSD: costSum
                )
            }

            let tb = dayKeyCache.dayAndHourInfo(for: ts)
            allHistoryTimestampedTurnCount += 1
            if tb.weekdayMon0 < 7 && tb.hourOfDay >= 0 && tb.hourOfDay < 24 {
                let mIdx = Int(tb.weekdayMon0) * 24 + tb.hourOfDay
                allHistoryMatrixCells[mIdx].requestCount += 1
                allHistoryMatrixCells[mIdx].totalTokens = UsageTokenLimits.saturatingAdd(allHistoryMatrixCells[mIdx].totalTokens, turnTotal)
                if isPriced, let costDec = costTotalUSD {
                    allHistoryMatrixCells[mIdx].pricedRequestCount += 1
                    allHistoryMatrixCells[mIdx].totalCostUSD.add(pico: totalCostPico, exact: costDec)
                } else {
                    allHistoryMatrixCells[mIdx].unpricedRequestCount += 1
                }
            }
            if var dayRec = allHistoryDaysByCivil[tb.civilDayNumber] {
                dayRec.requestCount += 1
                dayRec.totalTokens = UsageTokenLimits.saturatingAdd(dayRec.totalTokens, turnTotal)
                if isPriced, let costDec = costTotalUSD {
                    dayRec.pricedRequestCount += 1
                    dayRec.totalCostUSD.add(pico: totalCostPico, exact: costDec)
                } else {
                    dayRec.unpricedRequestCount += 1
                }
                allHistoryDaysByCivil[tb.civilDayNumber] = dayRec
            } else {
                var costSum = FastDecimalSum()
                if isPriced, let costDec = costTotalUSD {
                    costSum.add(pico: totalCostPico, exact: costDec)
                }
                allHistoryDaysByCivil[tb.civilDayNumber] = HistoricalDayRecord(
                    dayKey: tb.dayKey,
                    dayStart: tb.dayStart,
                    civilDayNumber: tb.civilDayNumber,
                    requestCount: 1,
                    pricedRequestCount: isPriced ? 1 : 0,
                    unpricedRequestCount: isPriced ? 0 : 1,
                    totalTokens: turnTotal,
                    totalCostUSD: costSum
                )
            }
        }

        @inline(__always)
        func recordTurn(_ turn: RawUsageTurn) {
            if turn.isEmptyUsage {
                return
            }

            // Always accumulate epoch-hour buckets AND full-history activity rhythm across all
            // deduplicated non-empty timestamped turns BEFORE applying window bounds, ensuring
            // `rolling5hBurnRate`, `rolling5hBurnRateDetail`, and `historicalRhythm` are
            // range-invariant and bit-identical between `UsagePreparedIndex` and direct `aggregate`.
            if cutoff != nil || windowEndExclusive != nil {
                guard let ts = turn.timestamp else {
                    return
                }
                let belowStart = cutoff.map { ts < $0 } ?? false
                let atOrAboveEnd = windowEndExclusive.map { ts >= $0 } ?? false
                if belowStart || atOrAboveEnd {
                    recordOutOfWindowTimestampedTurn(turn, ts: ts)
                    return
                }
            }

            let isSharedGenerationTiming: Bool = {
                guard let key = sharedGenKey(for: turn) else { return false }
                return sharedGenerationKeys.contains(key)
            }()

            let resolution = resolveCachedModel(
                rawModelID: turn.rawModelID,
                displayLabel: turn.displayLabel,
                catalog: catalog,
                modelCache: &modelCache
            )
            let tierKey = CalibrationTierKey(
                familyID: resolution.normalized.canonicalFamilyID,
                effortTier: resolution.effortTier
            )
            let bounds = tierBounds[tierKey]
                ?? familyBounds[resolution.normalized.canonicalFamilyID]
                ?? SpeedEnvelopeBounds.coldStartDefault

            if let pair = prepareTurn(
                turn,
                catalog: catalog,
                conversationResolver: conversationResolver,
                modelCache: &modelCache,
                dayKeyCache: &dayKeyCache,
                slotBuilder: &slotBuilder,
                lowerDecodeTPS: bounds.lowerDecodeTPS,
                upperDecodeTPS: bounds.upperDecodeTPS,
                isSharedGenerationTiming: isSharedGenerationTiming
            ) {
                if pair.row.hasTimestamp {
                    let hourIdx = pair.row.hourEpochIndex
                    if var existing = epochHoursByIndex[hourIdx] {
                        existing.requestCount += 1
                        existing.totalTokens = UsageTokenLimits.saturatingAdd(existing.totalTokens, pair.row.totalTokens)
                        if pair.row.isPriced {
                            existing.pricedRequestCount += 1
                            if let rare = pair.rareDecimals {
                                existing.totalCostUSD.addExact(rare.totalUSD)
                            } else {
                                existing.totalCostUSD.addPico(pair.row.totalCostPico)
                            }
                        } else {
                            existing.unpricedRequestCount += 1
                        }
                        epochHoursByIndex[hourIdx] = existing
                    } else {
                        var costSum = FastDecimalSum()
                        if pair.row.isPriced {
                            if let rare = pair.rareDecimals {
                                costSum.addExact(rare.totalUSD)
                            } else {
                                costSum.addPico(pair.row.totalCostPico)
                            }
                        }
                        epochHoursByIndex[hourIdx] = EpochHourRecord(
                            hourEpochIndex: hourIdx,
                            requestCount: 1,
                            pricedRequestCount: pair.row.isPriced ? 1 : 0,
                            unpricedRequestCount: pair.row.isPriced ? 0 : 1,
                            totalTokens: pair.row.totalTokens,
                            totalCostUSD: costSum
                        )
                    }

                    allHistoryTimestampedTurnCount += 1
                    if pair.row.localWeekdayMon0 < 7 && pair.row.localHour < 24 {
                        let mIdx = Int(pair.row.localWeekdayMon0) * 24 + Int(pair.row.localHour)
                        allHistoryMatrixCells[mIdx].appendRow(pair.row, rare: pair.rareDecimals)
                    }
                    let dSlot = Int(pair.row.daySlot)
                    if dSlot >= 0 && dSlot < slotBuilder.days.count {
                        let dayInfo = slotBuilder.days[dSlot]
                        if var dayRec = allHistoryDaysByCivil[dayInfo.civilDayNumber] {
                            dayRec.requestCount += 1
                            dayRec.totalTokens = UsageTokenLimits.saturatingAdd(dayRec.totalTokens, pair.row.totalTokens)
                            if pair.row.isPriced {
                                dayRec.pricedRequestCount += 1
                                if let rare = pair.rareDecimals {
                                    dayRec.totalCostUSD.addExact(rare.totalUSD)
                                } else {
                                    dayRec.totalCostUSD.addPico(pair.row.totalCostPico)
                                }
                            } else {
                                dayRec.unpricedRequestCount += 1
                            }
                            allHistoryDaysByCivil[dayInfo.civilDayNumber] = dayRec
                        } else {
                            var costSum = FastDecimalSum()
                            if pair.row.isPriced {
                                if let rare = pair.rareDecimals {
                                    costSum.addExact(rare.totalUSD)
                                } else {
                                    costSum.addPico(pair.row.totalCostPico)
                                }
                            }
                            allHistoryDaysByCivil[dayInfo.civilDayNumber] = HistoricalDayRecord(
                                dayKey: dayInfo.dayKey,
                                dayStart: dayInfo.dayStart,
                                civilDayNumber: dayInfo.civilDayNumber,
                                requestCount: 1,
                                pricedRequestCount: pair.row.isPriced ? 1 : 0,
                                unpricedRequestCount: pair.row.isPriced ? 0 : 1,
                                totalTokens: pair.row.totalTokens,
                                totalCostUSD: costSum
                            )
                        }
                    }
                }
                let idx = pairs.count
                pairs.append(pair)
                if pair.row.hasTimestamp {
                    order.append(TimeIndexSortKey(timestamp: pair.row.timestampRef, index: idx, hasTimestamp: true))
                } else {
                    order.append(TimeIndexSortKey(timestamp: 0, index: idx, hasTimestamp: false))
                }
            }
        }

        pairs.reserveCapacity(canonicalTurns.count)
        order.reserveCapacity(canonicalTurns.count)
        for turn in canonicalTurns {
            recordTurn(turn)
        }

        // Sort lightweight 24-byte zero-ARC index keys instead of swapping ~500-byte structs.
        order.sort { lhs, rhs in
            isRowOrderedBefore(
                lhsHasTimestamp: lhs.hasTimestamp,
                lhsTimestampRef: lhs.timestamp,
                lhsTurnKey: pairs[lhs.index].record.turnKey,
                rhsHasTimestamp: rhs.hasTimestamp,
                rhsTimestampRef: rhs.timestamp,
                rhsTurnKey: pairs[rhs.index].record.turnKey
            )
        }

        var pricingByFamily: [String: PricingCatalog.PreparedModelPricing] = [:]
        pricingByFamily.reserveCapacity(modelCache.count)
        for resolution in modelCache.values {
            if let prepared = resolution.preparedPricing {
                pricingByFamily[resolution.normalized.canonicalFamilyID] = prepared
            }
        }

        let sortedEpochHours = epochHoursByIndex.values.sorted { $0.hourEpochIndex < $1.hourEpochIndex }
        let sortedHistoryDays = allHistoryDaysByCivil.values.sorted { $0.civilDayNumber < $1.civilDayNumber }

        let incrementalArtifacts: IncrementalBuildArtifacts?
        if captureIncrementalState && !order.isEmpty {
            var familyAnchors: [String: AnchorPoolState] = [:]
            familyAnchors.reserveCapacity(familyCollectors.count)
            for (famID, collector) in familyCollectors {
                familyAnchors[famID] = AnchorPoolState(
                    tier1: collector.tier1,
                    tier2: collector.tier2,
                    tier3: collector.tier3
                )
            }
            var tierAnchors: [CalibrationTierKey: AnchorPoolState] = [:]
            tierAnchors.reserveCapacity(tierCollectors.count)
            for (tierKey, collector) in tierCollectors {
                tierAnchors[tierKey] = AnchorPoolState(
                    tier1: collector.tier1,
                    tier2: collector.tier2,
                    tier3: collector.tier3
                )
            }
            incrementalArtifacts = IncrementalBuildArtifacts(
                modelCache: modelCache,
                dayKeyCache: dayKeyCache,
                sharedGenCounts: sharedGenCounts,
                familyAnchors: familyAnchors,
                tierAnchors: tierAnchors,
                familyBounds: familyBounds,
                tierBounds: tierBounds
            )
        } else {
            incrementalArtifacts = nil
        }

        return PreparedBatch(
            pairs: pairs,
            order: order,
            pricingByFamily: pricingByFamily,
            slotBuilder: slotBuilder,
            epochHours: sortedEpochHours,
            allHistoryMatrixCells: allHistoryMatrixCells,
            allHistoryDays: sortedHistoryDays,
            allHistoryTimestampedTurnCount: allHistoryTimestampedTurnCount,
            incrementalArtifacts: incrementalArtifacts
        )
    }

    @inline(__always)
    private static func clampedTotalTokens(of turn: RawUsageTurn) -> Int64 {
        let input = UsageTokenLimits.clampField(turn.inputTokens)
        let output = UsageTokenLimits.clampField(turn.outputTokens)
        let cacheRead = UsageTokenLimits.clampField(turn.cacheReadTokens)
        let cacheWrite5m = UsageTokenLimits.clampField(turn.cacheWriteTokens)
        let cacheWrite1h = UsageTokenLimits.clampField(turn.cacheWrite1hTokens)
        let cacheWrite = UsageTokenLimits.saturatingAdd(cacheWrite5m, cacheWrite1h)
        let promptA = UsageTokenLimits.saturatingAdd(input, cacheRead)
        let prompt = UsageTokenLimits.saturatingAdd(promptA, cacheWrite)
        return UsageTokenLimits.saturatingAdd(prompt, output)
    }

    private static func resolveCachedModel(
        rawModelID: String,
        displayLabel: String?,
        catalog: PricingCatalog,
        modelCache: inout [ModelLookupCacheKey: CachedModelResolution]
    ) -> CachedModelResolution {
        let cacheKey = ModelLookupCacheKey(rawModelID: rawModelID, displayLabel: displayLabel)
        if let existing = modelCache[cacheKey] {
            return existing
        }
        let normalized = ModelIDNormalizer.normalize(
            rawModelID: rawModelID,
            displayLabel: displayLabel
        )
        let prepared = catalog.preparePricing(for: normalized)
        let trimmedDisplayLabel = displayLabel?.trimmingCharacters(in: .whitespacesAndNewlines)
        let nativeFallbackDisplay = (trimmedDisplayLabel?.isEmpty == false) ? trimmedDisplayLabel : nil
        let defaultDisplay = normalized.canonicalDisplayName
            ?? nativeFallbackDisplay
            ?? ModelIDNormalizer.displayName(for: normalized.canonicalFamilyID)
        let displayModelID = resolveDisplayModelID(
            rawModelID: rawModelID,
            displayLabel: displayLabel,
            canonicalFamilyID: normalized.canonicalFamilyID
        )
        let supportsCaching = ModelIDNormalizer.supportsContextCaching(canonicalFamilyID: normalized.canonicalFamilyID)
        let effortTier = ModelIDNormalizer.extractEffortTier(
            rawModelID: rawModelID,
            displayLabel: displayLabel
        )
        let created = CachedModelResolution(
            normalized: normalized,
            preparedPricing: prepared,
            defaultDisplayName: defaultDisplay,
            displayModelID: displayModelID,
            supportsCaching: supportsCaching,
            effortTier: effortTier
        )
        modelCache[cacheKey] = created
        return created
    }

    private static func prepareTurn(
        _ turn: RawUsageTurn,
        catalog: PricingCatalog,
        conversationResolver: ConversationTreeResolver,
        modelCache: inout [ModelLookupCacheKey: CachedModelResolution],
        dayKeyCache: inout DayKeyCache,
        slotBuilder: inout SlotCatalogBuilder,
        lowerDecodeTPS: Double,
        upperDecodeTPS: Double,
        isSharedGenerationTiming: Bool
    ) -> PreparedRecordPair? {
        let resolution = resolveCachedModel(
            rawModelID: turn.rawModelID,
            displayLabel: turn.displayLabel,
            catalog: catalog,
            modelCache: &modelCache
        )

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
        let costComputation: TurnCostComputation = {
            if let pricingOutcome {
                return computeTurnCost(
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
        let costBreakdown = costComputation.breakdown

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

        let stepTotalDurationMs: Int64? = {
            if let ttft = validTTFTMs, let streaming = validStreamingMs {
                return UsageTokenLimits.saturatingAdd(ttft, streaming)
            }
            return nil
        }()

        let speedEval = evaluateTurnSpeed(
            hasNativeTiming: turn.hasNativeTiming,
            output: output,
            validStreamingMs: validStreamingMs,
            stepTotalDurationMs: stepTotalDurationMs,
            lowerDecodeTPS: lowerDecodeTPS,
            upperDecodeTPS: upperDecodeTPS,
            isSharedGenerationTiming: isSharedGenerationTiming
        )
        let qualifiedE2EDurationMs = speedEval.qualifiedE2EDurationMs
        let stepE2ETPS = speedEval.stepE2ETPS
        let estSpeedExclusion = speedEval.estSpeedExclusion
        let qualifiedStreamingMs = speedEval.qualifiedStreamingMs
        let stepDecodeTPS = speedEval.stepDecodeTPS
        let speedExclusion = speedEval.speedExclusion
        let speedMeasurementKind = speedEval.speedMeasurementKind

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
            estimatedTokensPerSecond: stepE2ETPS,
            estimatedSpeedExclusionReason: estSpeedExclusion,
            speedExclusionReason: speedExclusion,
            speedMeasurementKind: speedMeasurementKind,
            costBreakdown: costBreakdown,
            source: turn.source,
            responseID: turn.responseID,
            clientSurface: turn.clientSurface,
            effortTier: resolution.effortTier
        )

        let timeBucketInfo = turn.timestamp.map { dayKeyCache.dayAndHourInfo(for: $0) }
        let resolvedDisplay: String? = {
            if let d = resolvedPricing?.displayName, !d.isEmpty {
                return d
            }
            return nil
        }()
        let resolvedConv = conversationResolver.resolveConversation(turn.conversationID)

        // Pre-assign dense integer slots once per turn so AggregationState.append is 100% O(1) flat array indexing.
        let modelSlot = slotBuilder.internModel(
            familyID: familyID,
            defaultDisplayName: resolution.defaultDisplayName,
            defaultProviderID: normalized.preferredProviders.first,
            supportsCaching: resolution.supportsCaching
        )
        let daySlot: Int32
        let hourSlot: Int32
        let localWeekdayMon0: UInt8
        let localHour: UInt8
        if let tb = timeBucketInfo {
            daySlot = slotBuilder.internDay(key: tb.dayKey, start: tb.dayStart, civilDayNumber: tb.civilDayNumber)
            hourSlot = slotBuilder.internHour(key: tb.hourKey, start: tb.hourStart, hourOfDay: tb.hourOfDay)
            localWeekdayMon0 = tb.weekdayMon0
            localHour = UInt8(min(max(tb.hourOfDay, 0), 23))
        } else {
            daySlot = -1
            hourSlot = -1
            localWeekdayMon0 = 255
            localHour = 255
        }
        let hourEpochIndex: Int64 = turn.timestamp.map(UsageAggregator.epochHourIndex(for:)) ?? 0
        let sessionSlot = slotBuilder.internSession(
            rootConversationID: resolvedConv.rootConversationID,
            resolver: conversationResolver
        )
        let subagentSlot: Int32
        if turn.conversationID != resolvedConv.rootConversationID {
            subagentSlot = slotBuilder.internSubagent(
                conversationID: turn.conversationID,
                agentName: resolvedConv.subagentName ?? fallbackSubagentName(for: turn.conversationID),
                nestingDepth: max(1, resolvedConv.effectiveDepth),
                sessionSlot: sessionSlot
            )
        } else {
            subagentSlot = -1
        }
        let requestDisplaySlot = slotBuilder.internDisplayName(requestDisplayName)
        let resolvedDisplaySlot: Int32 = resolvedDisplay.map { slotBuilder.internDisplayName($0) } ?? -1
        let resolvedProviderSlot: Int32 = (resolvedPricing?.matchedProviderID).map { slotBuilder.internProviderID($0) } ?? -1

        let isPriced = costBreakdown.totalUSD != nil
        let pricingTierBit: UInt8 = {
            guard isPriced, let tier = costBreakdown.provenance.sourceTier else { return 0 }
            switch tier {
            case .modelsDev: return 1
            case .liteLLM: return 2
            case .bundled: return 4
            case .rateSchedule: return 8
            }
        }()
        let surfaceCode: UInt8 = {
            switch turn.clientSurface ?? .unknown {
            case .unknown: return 0
            case .antigravity: return 1
            case .antigravityCLI: return 2
            case .antigravityIDE: return 3
            case .antigravityACP: return 4
            }
        }()
        let effectiveSurface: UsageClientSurface = {
            if let s = turn.clientSurface, s != .unknown {
                return s
            }
            return conversationResolver.clientSurface(
                for: turn.conversationID,
                rootConversationID: resolvedConv.rootConversationID
            )
        }()
        let surfaceSlot = UsageAggregator.surfaceSlotIndex(for: effectiveSurface)
        let effortSlot = resolution.effortTier.slotIndex

        // Pre-compute exact fixed-point Int64 picodollars (1e-12 USD); keep lossless Decimal fallback only for rare extremes.
        let totalCostPico: Int64
        let inputCostPico: Int64
        let outputCostPico: Int64
        let cacheReadCostPico: Int64
        let cacheWriteCostPico: Int64
        let cacheNetSavingsPico: Int64
        let longContextSurchargePico: Int64
        let rareDecimals: RareTurnDecimals?
        var hasRareFallback = false

        if isPriced {
            let totalDec = costBreakdown.totalUSD ?? .zero
            let inDec = costBreakdown.inputUSD ?? .zero
            let outDec = costBreakdown.outputUSD ?? .zero
            let crDec = costBreakdown.cacheReadUSD ?? .zero
            let cw5Dec = costBreakdown.cacheWrite5mUSD ?? .zero
            let cw1hDec = costBreakdown.cacheWrite1hUSD ?? .zero
            let cwDec = cw1hDec.isZero ? cw5Dec : (cw5Dec.isZero ? cw1hDec : (cw5Dec + cw1hDec))

            if let tP = exactPicodollars(from: totalDec),
               let iP = exactPicodollars(from: inDec),
               let oP = exactPicodollars(from: outDec),
               let crP = exactPicodollars(from: crDec),
               let cwP = exactPicodollars(from: cwDec),
               let netP = exactPicodollars(from: costComputation.cacheNetSavingsUSD),
               let surP = exactPicodollars(from: costComputation.longContextSurchargeUSD) {
                totalCostPico = tP
                inputCostPico = iP
                outputCostPico = oP
                cacheReadCostPico = crP
                cacheWriteCostPico = cwP
                cacheNetSavingsPico = netP
                longContextSurchargePico = surP
                rareDecimals = nil
            } else {
                totalCostPico = 0
                inputCostPico = 0
                outputCostPico = 0
                cacheReadCostPico = 0
                cacheWriteCostPico = 0
                cacheNetSavingsPico = 0
                longContextSurchargePico = 0
                hasRareFallback = true
                rareDecimals = RareTurnDecimals(
                    totalUSD: totalDec,
                    inputUSD: inDec,
                    outputUSD: outDec,
                    cacheReadUSD: crDec,
                    cacheWriteUSD: cwDec,
                    cacheNetSavingsUSD: costComputation.cacheNetSavingsUSD,
                    longContextSurchargeUSD: costComputation.longContextSurchargeUSD
                )
            }
        } else {
            totalCostPico = 0
            inputCostPico = 0
            outputCostPico = 0
            cacheReadCostPico = 0
            cacheWriteCostPico = 0
            cacheNetSavingsPico = 0
            longContextSurchargePico = 0
            rareDecimals = nil
        }

        var flags: UInt8 = 0
        if turn.hasExplicitCacheFields { flags |= PreparedTurnRow.flagHasExplicitCacheFields }
        if turnCacheHitRate != nil { flags |= PreparedTurnRow.flagHasCacheHitRate }
        if isPriced { flags |= PreparedTurnRow.flagIsPriced }
        if costBreakdown.usedAboveThresholdRates { flags |= PreparedTurnRow.flagUsedAboveThreshold }
        if hasRareFallback { flags |= PreparedTurnRow.flagHasRareDecimalFallback }
        if turn.timestamp != nil { flags |= PreparedTurnRow.flagHasTimestamp }
        if turn.thinkingTokens != nil { flags |= PreparedTurnRow.flagHasThinkingTokens }

        let row = PreparedTurnRow(
            modelSlot: modelSlot,
            daySlot: daySlot,
            hourSlot: hourSlot,
            sessionSlot: sessionSlot,
            subagentSlot: subagentSlot,
            requestDisplaySlot: requestDisplaySlot,
            resolvedDisplaySlot: resolvedDisplaySlot,
            resolvedProviderSlot: resolvedProviderSlot,
            flags: flags,
            pricingTierBit: pricingTierBit,
            surfaceCode: surfaceCode,
            effortSlot: effortSlot,
            surfaceSlot: surfaceSlot,
            localWeekdayMon0: localWeekdayMon0,
            localHour: localHour,
            hourEpochIndex: hourEpochIndex,
            inputTokens: input,
            outputTokens: output,
            thinkingTokens: thinkingClamped ?? 0,
            cacheReadTokens: cacheRead,
            cacheWrite5mTokens: cacheWrite5m,
            cacheWrite1hTokens: cacheWrite1h,
            totalPromptTokens: turnPrompt,
            totalTokens: turnTotal,
            ttftMs: validTTFTMs ?? -1,
            qualifiedStreamingMs: qualifiedStreamingMs ?? -1,
            qualifiedE2EDurationMs: qualifiedE2EDurationMs ?? -1,
            timestampRef: turn.timestamp?.timeIntervalSinceReferenceDate ?? 0.0,
            totalCostPico: totalCostPico,
            inputCostPico: inputCostPico,
            outputCostPico: outputCostPico,
            cacheReadCostPico: cacheReadCostPico,
            cacheWriteCostPico: cacheWriteCostPico,
            cacheNetSavingsPico: cacheNetSavingsPico,
            longContextSurchargePico: longContextSurchargePico
        )
        return PreparedRecordPair(record: record, row: row, rareDecimals: rareDecimals, sourceTurn: turn)
    }

    /// 100% zero-ARC, trivial POD row consumed by `AggregationState.append`.
    /// Eliminates all `String` hashing, `Dictionary` lookups, `Decimal` ops, and ARC traffic on the hot path.
    internal struct PreparedTurnRow: Sendable {
        static let flagHasExplicitCacheFields: UInt8 = 1 << 0
        static let flagHasCacheHitRate: UInt8 = 1 << 1
        static let flagIsPriced: UInt8 = 1 << 2
        static let flagUsedAboveThreshold: UInt8 = 1 << 3
        static let flagHasRareDecimalFallback: UInt8 = 1 << 4
        static let flagHasTimestamp: UInt8 = 1 << 5
        static let flagHasThinkingTokens: UInt8 = 1 << 6

        let modelSlot: Int32
        let daySlot: Int32
        let hourSlot: Int32
        let sessionSlot: Int32
        let subagentSlot: Int32
        let requestDisplaySlot: Int32
        let resolvedDisplaySlot: Int32
        let resolvedProviderSlot: Int32

        let flags: UInt8
        let pricingTierBit: UInt8
        let surfaceCode: UInt8
        let effortSlot: UInt8
        let surfaceSlot: UInt8
        let localWeekdayMon0: UInt8
        let localHour: UInt8
        let hourEpochIndex: Int64

        let inputTokens: Int64
        let outputTokens: Int64
        let thinkingTokens: Int64
        let cacheReadTokens: Int64
        let cacheWrite5mTokens: Int64
        let cacheWrite1hTokens: Int64
        let totalPromptTokens: Int64
        let totalTokens: Int64

        let ttftMs: Int64
        let qualifiedStreamingMs: Int64
        let qualifiedE2EDurationMs: Int64
        let timestampRef: Double

        let totalCostPico: Int64
        let inputCostPico: Int64
        let outputCostPico: Int64
        let cacheReadCostPico: Int64
        let cacheWriteCostPico: Int64
        let cacheNetSavingsPico: Int64
        let longContextSurchargePico: Int64

        @inline(__always) var hasExplicitCacheFields: Bool { (flags & Self.flagHasExplicitCacheFields) != 0 }
        @inline(__always) var hasCacheHitRate: Bool { (flags & Self.flagHasCacheHitRate) != 0 }
        @inline(__always) var isPriced: Bool { (flags & Self.flagIsPriced) != 0 }
        @inline(__always) var usedAboveThreshold: Bool { (flags & Self.flagUsedAboveThreshold) != 0 }
        @inline(__always) var hasRareDecimalFallback: Bool { (flags & Self.flagHasRareDecimalFallback) != 0 }
        @inline(__always) var hasTimestamp: Bool { (flags & Self.flagHasTimestamp) != 0 }
        @inline(__always) var hasThinkingTokens: Bool { (flags & Self.flagHasThinkingTokens) != 0 }

        func withSpeedTiming(
            qualifiedStreamingMs: Int64,
            qualifiedE2EDurationMs: Int64
        ) -> PreparedTurnRow {
            PreparedTurnRow(
                modelSlot: modelSlot,
                daySlot: daySlot,
                hourSlot: hourSlot,
                sessionSlot: sessionSlot,
                subagentSlot: subagentSlot,
                requestDisplaySlot: requestDisplaySlot,
                resolvedDisplaySlot: resolvedDisplaySlot,
                resolvedProviderSlot: resolvedProviderSlot,
                flags: flags,
                pricingTierBit: pricingTierBit,
                surfaceCode: surfaceCode,
                effortSlot: effortSlot,
                surfaceSlot: surfaceSlot,
                localWeekdayMon0: localWeekdayMon0,
                localHour: localHour,
                hourEpochIndex: hourEpochIndex,
                inputTokens: inputTokens,
                outputTokens: outputTokens,
                thinkingTokens: thinkingTokens,
                cacheReadTokens: cacheReadTokens,
                cacheWrite5mTokens: cacheWrite5mTokens,
                cacheWrite1hTokens: cacheWrite1hTokens,
                totalPromptTokens: totalPromptTokens,
                totalTokens: totalTokens,
                ttftMs: ttftMs,
                qualifiedStreamingMs: qualifiedStreamingMs,
                qualifiedE2EDurationMs: qualifiedE2EDurationMs,
                timestampRef: timestampRef,
                totalCostPico: totalCostPico,
                inputCostPico: inputCostPico,
                outputCostPico: outputCostPico,
                cacheReadCostPico: cacheReadCostPico,
                cacheWriteCostPico: cacheWriteCostPico,
                cacheNetSavingsPico: cacheNetSavingsPico,
                longContextSurchargePico: longContextSurchargePico
            )
        }

        func withConversationSlots(
            sessionSlot: Int32,
            subagentSlot: Int32,
            surfaceSlot: UInt8
        ) -> PreparedTurnRow {
            PreparedTurnRow(
                modelSlot: modelSlot,
                daySlot: daySlot,
                hourSlot: hourSlot,
                sessionSlot: sessionSlot,
                subagentSlot: subagentSlot,
                requestDisplaySlot: requestDisplaySlot,
                resolvedDisplaySlot: resolvedDisplaySlot,
                resolvedProviderSlot: resolvedProviderSlot,
                flags: flags,
                pricingTierBit: pricingTierBit,
                surfaceCode: surfaceCode,
                effortSlot: effortSlot,
                surfaceSlot: surfaceSlot,
                localWeekdayMon0: localWeekdayMon0,
                localHour: localHour,
                hourEpochIndex: hourEpochIndex,
                inputTokens: inputTokens,
                outputTokens: outputTokens,
                thinkingTokens: thinkingTokens,
                cacheReadTokens: cacheReadTokens,
                cacheWrite5mTokens: cacheWrite5mTokens,
                cacheWrite1hTokens: cacheWrite1hTokens,
                totalPromptTokens: totalPromptTokens,
                totalTokens: totalTokens,
                ttftMs: ttftMs,
                qualifiedStreamingMs: qualifiedStreamingMs,
                qualifiedE2EDurationMs: qualifiedE2EDurationMs,
                timestampRef: timestampRef,
                totalCostPico: totalCostPico,
                inputCostPico: inputCostPico,
                outputCostPico: outputCostPico,
                cacheReadCostPico: cacheReadCostPico,
                cacheWriteCostPico: cacheWriteCostPico,
                cacheNetSavingsPico: cacheNetSavingsPico,
                longContextSurchargePico: longContextSurchargePico
            )
        }
    }

    /// Exact `Int64` picodollar (`1e-12` USD) accumulator with automatic lossless `Decimal` fallback
    /// for sub-picodollar or extreme-magnitude values. Eliminates `NSDecimalAdd` C-call overhead on hot loops.
    internal struct FastDecimalSum: Sendable {
        var pico: Int64 = 0
        var overflow: Decimal = 0
        var hasOverflow: Bool = false

        @inline(__always)
        var isZero: Bool {
            pico == 0 && !hasOverflow
        }

        @inline(__always)
        mutating func addPico(_ p: Int64) {
            if p == 0 { return }
            let (sum, didOverflow) = pico.addingReportingOverflow(p)
            if !didOverflow {
                pico = sum
                return
            }
            var raw = Decimal(p)
            var scaled = Decimal()
            NSDecimalMultiplyByPowerOf10(&scaled, &raw, -12, .plain)
            overflow += scaled
            hasOverflow = true
        }

        @inline(__always)
        mutating func addExact(_ exact: Decimal) {
            if !exact.isZero {
                overflow += exact
                hasOverflow = true
            }
        }

        @inline(__always)
        mutating func add(pico turnPico: Int64?, exact: Decimal) {
            if let p = turnPico {
                addPico(p)
                return
            }
            addExact(exact)
        }

        @inline(__always)
        mutating func add(_ other: FastDecimalSum) {
            if other.pico != 0 {
                let (sum, didOverflow) = pico.addingReportingOverflow(other.pico)
                if !didOverflow {
                    pico = sum
                } else {
                    var raw = Decimal(other.pico)
                    var scaled = Decimal()
                    NSDecimalMultiplyByPowerOf10(&scaled, &raw, -12, .plain)
                    overflow += scaled
                    hasOverflow = true
                }
            }
            if other.hasOverflow {
                overflow += other.overflow
                hasOverflow = true
            }
        }

        func toDecimal() -> Decimal {
            var result: Decimal
            if pico == 0 {
                result = .zero
            } else {
                var raw = Decimal(pico)
                var scaled = Decimal()
                NSDecimalMultiplyByPowerOf10(&scaled, &raw, -12, .plain)
                result = scaled
            }
            if hasOverflow {
                result += overflow
            }
            return result
        }

        @inline(__always)
        func toDoubleFast() -> Double {
            if !hasOverflow {
                return Double(pico) / 1_000_000_000_000.0
            }
            return UsageAggregator.decimalToDouble(toDecimal())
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

    internal struct AggregationState {
        var collectHourlyBuckets: Bool
        let catalogs: SlotCatalogs

        // Dense sparse-set slot mappers (zero Dictionary, zero String hashing, zero ARC!)
        var modelSlotToLocal: [Int32]
        var daySlotToLocal: [Int32]
        var hourSlotToLocal: [Int32]
        var sessionSlotToLocal: [Int32]
        var subagentSlotToLocal: [Int32]

        init(
            includeHourlyBuckets: Bool = false,
            catalogs: SlotCatalogs = .empty
        ) {
            self.collectHourlyBuckets = includeHourlyBuckets
            self.catalogs = catalogs
            self.modelSlotToLocal = [Int32](repeating: -1, count: catalogs.models.count)
            self.daySlotToLocal = [Int32](repeating: -1, count: catalogs.days.count)
            self.hourSlotToLocal = includeHourlyBuckets ? [Int32](repeating: -1, count: catalogs.hours.count) : []
            self.sessionSlotToLocal = [Int32](repeating: -1, count: catalogs.sessions.count)
            self.subagentSlotToLocal = [Int32](repeating: -1, count: catalogs.subagents.count)
        }

        mutating func stopCollectingHourlyBuckets() {
            collectHourlyBuckets = false
            hours.removeAll(keepingCapacity: false)
            hourSlotToLocal.removeAll(keepingCapacity: false)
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
        var pricedInputTokens: Int64 = 0
        var pricedOutputTokens: Int64 = 0
        var pricedThinkingTokens: Int64 = 0
        var pricedCacheReadTokens: Int64 = 0
        var pricedCacheWrite5mTokens: Int64 = 0
        var pricedCacheWrite1hTokens: Int64 = 0
        var thinkingReportedRequestCount: Int = 0

        // FinOps accumulators (exact Int64 picodollars with lossless Decimal fallback)
        var freshInputUSD = FastDecimalSum()
        var outputUSD = FastDecimalSum()
        var cacheReadUSD = FastDecimalSum()
        var cacheWriteUSD = FastDecimalSum()
        var longContextSurchargeUSD = FastDecimalSum()
        var longContextRequestCount: Int = 0

        var overallDecodeOutputSum: Int64 = 0
        var overallDecodeStreamingMsSum: Int64 = 0
        var overallE2EOutputSum: Int64 = 0
        var overallE2ETotalMsSum: Int64 = 0
        var overallTTFTSamples: [Int64] = []

        // Dense active-only flat arrays (zero CoW, zero Dictionary, zero Set)
        var models: [ModelAccumulator] = []
        var days: [DailyAccumulator] = []
        var hours: [HourlyAccumulator] = []
        var sessions: [SessionTreeAccumulator] = []
        var subagents: [SubagentAccumulator] = []

        // Fixed-size Priority 2 flat arrays (O(1) direct indexing, zero hashing, zero Calendar)
        var effortBuckets = [EffortAccumulator](repeating: EffortAccumulator(), count: 5)
        var surfaceBuckets = [SurfaceAccumulator](repeating: SurfaceAccumulator(), count: 5)
        var matrixCells = [MatrixCellAccumulator](repeating: MatrixCellAccumulator(), count: 168)
        var timestampedTurnCount: Int = 0
        var sessionSurfaceMasks: [UInt8] = []
        var subagentSurfaceMasks: [UInt8] = []

        mutating func append(recordIndex: Int, requestIndex: Int? = nil, row: PreparedTurnRow) {
            let input = row.inputTokens
            let output = row.outputTokens
            let thinking = row.thinkingTokens
            let cacheRead = row.cacheReadTokens
            let cacheWrite5m = row.cacheWrite5mTokens
            let cacheWrite1h = row.cacheWrite1hTokens
            let turnCacheWrite = UsageTokenLimits.saturatingAdd(cacheWrite5m, cacheWrite1h)
            let isPriced = row.isPriced
            let isRare = row.hasRareDecimalFallback
            let rare: RareTurnDecimals? = isRare ? catalogs.rareDecimalsByRecordIndex[recordIndex] : nil

            totalRequests += 1
            totalInputTokens = UsageTokenLimits.saturatingAdd(totalInputTokens, input)
            totalOutputTokens = UsageTokenLimits.saturatingAdd(totalOutputTokens, output)
            totalThinkingTokens = UsageTokenLimits.saturatingAdd(totalThinkingTokens, thinking)
            totalCacheReadTokens = UsageTokenLimits.saturatingAdd(totalCacheReadTokens, cacheRead)
            totalCacheWrite5mTokens = UsageTokenLimits.saturatingAdd(totalCacheWrite5mTokens, cacheWrite5m)
            totalCacheWrite1hTokens = UsageTokenLimits.saturatingAdd(totalCacheWrite1hTokens, cacheWrite1h)
            if row.hasThinkingTokens {
                thinkingReportedRequestCount += 1
            }

            if isPriced {
                pricedRequests += 1
                pricedInputTokens = UsageTokenLimits.saturatingAdd(pricedInputTokens, input)
                pricedOutputTokens = UsageTokenLimits.saturatingAdd(pricedOutputTokens, output)
                pricedThinkingTokens = UsageTokenLimits.saturatingAdd(pricedThinkingTokens, thinking)
                pricedCacheReadTokens = UsageTokenLimits.saturatingAdd(pricedCacheReadTokens, cacheRead)
                pricedCacheWrite5mTokens = UsageTokenLimits.saturatingAdd(pricedCacheWrite5mTokens, cacheWrite5m)
                pricedCacheWrite1hTokens = UsageTokenLimits.saturatingAdd(pricedCacheWrite1hTokens, cacheWrite1h)
                if let rare {
                    freshInputUSD.addExact(rare.inputUSD)
                    outputUSD.addExact(rare.outputUSD)
                    cacheReadUSD.addExact(rare.cacheReadUSD)
                    cacheWriteUSD.addExact(rare.cacheWriteUSD)
                    if row.usedAboveThreshold {
                        longContextRequestCount += 1
                        longContextSurchargeUSD.addExact(rare.longContextSurchargeUSD)
                    }
                } else {
                    freshInputUSD.addPico(row.inputCostPico)
                    outputUSD.addPico(row.outputCostPico)
                    cacheReadUSD.addPico(row.cacheReadCostPico)
                    cacheWriteUSD.addPico(row.cacheWriteCostPico)
                    if row.usedAboveThreshold {
                        longContextRequestCount += 1
                        longContextSurchargeUSD.addPico(row.longContextSurchargePico)
                    }
                }
            } else {
                unpricedRequests += 1
            }

            let ttft = row.ttftMs
            let streamingMs = row.qualifiedStreamingMs
            if streamingMs >= 0 {
                let decodeSteps = max(0, output - 1)
                overallDecodeOutputSum = UsageTokenLimits.saturatingAdd(overallDecodeOutputSum, decodeSteps)
                overallDecodeStreamingMsSum = UsageTokenLimits.saturatingAdd(overallDecodeStreamingMsSum, streamingMs)
            }
            let e2eTotalMs = row.qualifiedE2EDurationMs
            if e2eTotalMs > 0 {
                overallE2EOutputSum = UsageTokenLimits.saturatingAdd(overallE2EOutputSum, output)
                overallE2ETotalMsSum = UsageTokenLimits.saturatingAdd(overallE2ETotalMsSum, e2eTotalMs)
            }
            if ttft >= 0 {
                overallTTFTSamples.append(ttft)
            }

            // 1. Model bucket — O(1) dense array lookup
            let rawModelSlot = Int(row.modelSlot)
            var modelLocal = Int(modelSlotToLocal[rawModelSlot])
            if modelLocal < 0 {
                modelLocal = models.count
                modelSlotToLocal[rawModelSlot] = Int32(modelLocal)
                models.append(ModelAccumulator(modelSlot: row.modelSlot))
            }
            models[modelLocal].appendRow(row, rare: rare, catalogs: catalogs)

            // 2. Day bucket — O(1) dense array lookup
            let rawDaySlot = Int(row.daySlot)
            if rawDaySlot >= 0 {
                var dayLocal = Int(daySlotToLocal[rawDaySlot])
                if dayLocal < 0 {
                    dayLocal = days.count
                    daySlotToLocal[rawDaySlot] = Int32(dayLocal)
                    days.append(DailyAccumulator(daySlot: row.daySlot))
                }
                days[dayLocal].appendRow(row, turnCacheWrite: turnCacheWrite, rare: rare)
            }

            // 3. Hour bucket — O(1) dense array lookup (24H / Today only)
            if collectHourlyBuckets {
                let rawHourSlot = Int(row.hourSlot)
                if rawHourSlot >= 0 {
                    var hourLocal = Int(hourSlotToLocal[rawHourSlot])
                    if hourLocal < 0 {
                        hourLocal = hours.count
                        hourSlotToLocal[rawHourSlot] = Int32(hourLocal)
                        hours.append(HourlyAccumulator(hourSlot: row.hourSlot))
                    }
                    hours[hourLocal].appendRow(row, turnCacheWrite: turnCacheWrite, rare: rare)
                }
            }

            // 4. Session Tree bucket — O(1) dense array lookup
            let rawSessionSlot = Int(row.sessionSlot)
            var sessionLocal = Int(sessionSlotToLocal[rawSessionSlot])
            if sessionLocal < 0 {
                sessionLocal = sessions.count
                sessionSlotToLocal[rawSessionSlot] = Int32(sessionLocal)
                sessions.append(SessionTreeAccumulator(sessionSlot: row.sessionSlot))
                sessionSurfaceMasks.append(0)
            }
            let surfaceBit = UInt8(1) << min(row.surfaceSlot, 4)
            sessionSurfaceMasks[sessionLocal] |= surfaceBit

            let rawSubagentSlot = Int(row.subagentSlot)
            if rawSubagentSlot >= 0 {
                var subLocal = Int(subagentSlotToLocal[rawSubagentSlot])
                let isNewSubagent = (subLocal < 0)
                if isNewSubagent {
                    subLocal = subagents.count
                    subagentSlotToLocal[rawSubagentSlot] = Int32(subLocal)
                    subagents.append(SubagentAccumulator(subagentSlot: row.subagentSlot))
                    subagentSurfaceMasks.append(0)
                    sessions[sessionLocal].subagentLocalIndices.append(Int32(subLocal))
                }
                subagentSurfaceMasks[subLocal] |= surfaceBit
                subagents[subLocal].appendRow(row, rare: rare, catalogs: catalogs)
            }

            sessions[sessionLocal].appendRow(
                recordIndex: Int32(requestIndex ?? recordIndex),
                row: row,
                isSubagent: rawSubagentSlot >= 0,
                rare: rare,
                catalogs: catalogs
            )

            // 5. Effort tier bucket — O(1) fixed-size array lookup
            effortBuckets[Int(row.effortSlot)].appendRow(row, turnCacheWrite: turnCacheWrite, rare: rare)

            // 6. Client surface bucket — O(1) fixed-size array lookup
            surfaceBuckets[Int(row.surfaceSlot)].appendRow(row, turnCacheWrite: turnCacheWrite, rare: rare)

            // 7. 7×24 activity matrix — O(1) fixed-size array lookup
            if row.hasTimestamp && row.localWeekdayMon0 < 7 && row.localHour < 24 {
                timestampedTurnCount += 1
                matrixCells[Int(row.localWeekdayMon0) * 24 + Int(row.localHour)].appendRow(row, rare: rare)
            }
        }

        func finalize(
            timeRange: UsageTimeRange,
            cutoffDate: Date? = nil,
            windowEndExclusive: Date? = nil,
            trendPaddingWindow: TrendPaddingWindow? = nil,
            now: Date,
            requests: [UsageRequestRecord],
            precomputedBurnRate: UsageBurnRateState? = nil,
            precomputedBurnRateDetail: UsageBurnRateDetail? = nil,
            precomputedHistoricalRhythm: UsageHistoricalRhythmSnapshot? = nil,
            previousCalendarHeatmap: UsageCalendarHeatmapSnapshot? = nil
        ) -> UsageAggregateSnapshot {
            var overallCacheEligibleRead: Int64 = 0
            var overallCacheEligiblePrompt: Int64 = 0
            var totalCostSum = FastDecimalSum()
            var summaries: [ModelUsageSummary] = []
            summaries.reserveCapacity(models.count)

            for acc in models {
                let slotInfo = catalogs.models[Int(acc.modelSlot)]
                if acc.pricedRequestCount > 0 {
                    totalCostSum.add(acc.totalCostUSD)
                }
                let promptA = UsageTokenLimits.saturatingAdd(acc.inputTokens, acc.cacheReadTokens)
                let promptB = UsageTokenLimits.saturatingAdd(acc.cacheWrite5mTokens, acc.cacheWrite1hTokens)
                let groupPrompt = UsageTokenLimits.saturatingAdd(promptA, promptB)
                let cachingApplicable = slotInfo.supportsCaching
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

                let estTPS: Double? = e2eTPS

                let medianTTFT = UsageAggregator.exactMedian(of: acc.ttftSamples)
                let provenance = UsageAggregator.summarizeProvenance(
                    pricedCount: acc.pricedRequestCount,
                    tierMask: acc.tierMask
                )
                let displayName = acc.minResolvedDisplaySlot >= 0
                    ? catalogs.displayNames[Int(acc.minResolvedDisplaySlot)]
                    : slotInfo.defaultDisplayName
                let providerID = acc.minResolvedProviderSlot >= 0
                    ? catalogs.providerIDs[Int(acc.minResolvedProviderSlot)]
                    : slotInfo.defaultProviderID
                let latestPricedDate: Date? = acc.hasLatestPricedTimestamp
                    ? Date(timeIntervalSinceReferenceDate: acc.latestPricedTimestampRef)
                    : nil

                summaries.append(
                    ModelUsageSummary(
                        canonicalFamilyID: slotInfo.canonicalFamilyID,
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
                        totalCostUSD: acc.pricedRequestCount > 0 ? acc.totalCostUSD.toDecimal() : nil,
                        pricedRequestCount: acc.pricedRequestCount,
                        unpricedRequestCount: acc.unpricedRequestCount,
                        costProvenance: provenance,
                        latestPricedTimestamp: latestPricedDate
                    )
                )
            }

            let totalCostUSD = totalCostSum.toDecimal()
            let sortedModels = UsageAggregator.sortModels(summaries, by: .costDescending)

            var dailyByKey: [String: DailyUsageBucket] = [:]
            dailyByKey.reserveCapacity(days.count + 32)
            for acc in days {
                let info = catalogs.days[Int(acc.daySlot)]
                dailyByKey[info.dayKey] = DailyUsageBucket(
                    dayKey: info.dayKey,
                    dayStart: info.dayStart,
                    requestCount: acc.requestCount,
                    inputTokens: acc.inputTokens,
                    outputTokens: acc.outputTokens,
                    cacheReadTokens: acc.cacheReadTokens,
                    cacheWriteTokens: acc.cacheWriteTokens,
                    totalTokens: acc.totalTokens,
                    totalCostUSD: acc.totalCostUSD.toDecimal(),
                    pricedRequestCount: acc.pricedRequestCount,
                    unpricedRequestCount: acc.unpricedRequestCount,
                    longContextRequestCount: acc.longContextRequestCount
                )
            }
            if case .daily(let padStart, let padEndInclusive) = trendPaddingWindow, !days.isEmpty {
                let startDay = catalogs.calendar.startOfDay(for: padStart)
                let endDay = catalogs.calendar.startOfDay(for: padEndInclusive)
                var cursor = startDay
                var steps = 0
                let maxPaddedDays = 1_830
                while cursor <= endDay && steps < maxPaddedDays {
                    let comps = catalogs.calendar.dateComponents([.year, .month, .day], from: cursor)
                    let key = UsageAggregator.formatISODate(
                        year: comps.year ?? 1970,
                        month: comps.month ?? 1,
                        day: comps.day ?? 1
                    )
                    if dailyByKey[key] == nil {
                        dailyByKey[key] = DailyUsageBucket(
                            dayKey: key,
                            dayStart: cursor,
                            requestCount: 0,
                            inputTokens: 0,
                            outputTokens: 0,
                            cacheReadTokens: 0,
                            cacheWriteTokens: 0,
                            totalTokens: 0,
                            totalCostUSD: .zero,
                            pricedRequestCount: 0,
                            unpricedRequestCount: 0,
                            longContextRequestCount: 0
                        )
                    }
                    guard let nextDay = catalogs.calendar.date(byAdding: .day, value: 1, to: cursor),
                          nextDay > cursor else {
                        break
                    }
                    cursor = nextDay
                    steps += 1
                }
            }
            let dailyBuckets = dailyByKey.values.sorted { $0.dayKey < $1.dayKey }

            var hourlyByKey: [String: HourlyUsageBucket] = [:]
            hourlyByKey.reserveCapacity(hours.count + 48)
            for acc in hours {
                let info = catalogs.hours[Int(acc.hourSlot)]
                hourlyByKey[info.hourKey] = HourlyUsageBucket(
                    hourKey: info.hourKey,
                    hourStart: info.hourStart,
                    hourOfDay: info.hourOfDay,
                    requestCount: acc.requestCount,
                    inputTokens: acc.inputTokens,
                    outputTokens: acc.outputTokens,
                    cacheReadTokens: acc.cacheReadTokens,
                    cacheWriteTokens: acc.cacheWriteTokens,
                    totalTokens: acc.totalTokens,
                    totalCostUSD: acc.totalCostUSD.toDecimal(),
                    pricedRequestCount: acc.pricedRequestCount,
                    unpricedRequestCount: acc.unpricedRequestCount,
                    longContextRequestCount: acc.longContextRequestCount
                )
            }
            if collectHourlyBuckets,
               case .hourly(let padStart, let padEndInclusive) = trendPaddingWindow,
               !hours.isEmpty {
                var dayKeyCache = DayKeyCache(calendar: catalogs.calendar)
                let startHour = catalogs.calendar.dateInterval(of: .hour, for: padStart)?.start ?? padStart
                var cursor = startHour
                var steps = 0
                let maxPaddedHours = 96
                while cursor <= padEndInclusive && steps < maxPaddedHours {
                    let tb = dayKeyCache.dayAndHourInfo(for: cursor)
                    if hourlyByKey[tb.hourKey] == nil {
                        hourlyByKey[tb.hourKey] = HourlyUsageBucket(
                            hourKey: tb.hourKey,
                            hourStart: tb.hourStart,
                            hourOfDay: tb.hourOfDay,
                            requestCount: 0,
                            inputTokens: 0,
                            outputTokens: 0,
                            cacheReadTokens: 0,
                            cacheWriteTokens: 0,
                            totalTokens: 0,
                            totalCostUSD: .zero,
                            pricedRequestCount: 0,
                            unpricedRequestCount: 0,
                            longContextRequestCount: 0
                        )
                    }
                    cursor = cursor.addingTimeInterval(3_600)
                    steps += 1
                }
            }
            let hourlyBuckets = hourlyByKey.values.sorted { $0.hourKey < $1.hourKey }

            let overallCacheHitRate: Double? = overallCacheEligiblePrompt > 0
                ? Double(overallCacheEligibleRead) / Double(overallCacheEligiblePrompt)
                : nil

            let overallDecodeTPS: Double? = overallDecodeStreamingMsSum > 0
                ? Double(overallDecodeOutputSum) / (Double(overallDecodeStreamingMsSum) / 1_000.0)
                : nil

            let overallE2ETPS: Double? = overallE2ETotalMsSum > 0
                ? Double(overallE2EOutputSum) / (Double(overallE2ETotalMsSum) / 1_000.0)
                : nil

            let overallEstTPS: Double? = overallE2ETPS

            let overallMedianTTFT = UsageAggregator.exactMedian(of: overallTTFTSamples)

            // Finalize Session Trees & roll up Workspaces using dense flat arrays (zero Dictionary!)
            var finalizedSessions: [UsageSessionTreeSummary] = []
            finalizedSessions.reserveCapacity(sessions.count)
            var workspaceSlotToLocal = [Int32](repeating: -1, count: catalogs.workspaces.count)
            var workspaceAccumulators: [WorkspaceAccumulator] = []
            workspaceAccumulators.reserveCapacity(min(catalogs.workspaces.count, sessions.count))
            var totalCacheNetSavingsSum = FastDecimalSum()
            var totalRootCostSum = FastDecimalSum()
            var totalSubagentCostSum = FastDecimalSum()
            var totalSubagentCount = 0

            for acc in sessions {
                totalCacheNetSavingsSum.add(acc.cacheNetSavingsUSD)
                totalRootCostSum.add(acc.rootCostUSD)
                totalSubagentCostSum.add(acc.subagentCostUSD)
                let sessionInfo = catalogs.sessions[Int(acc.sessionSlot)]
                let wsInfo = catalogs.workspaces[Int(sessionInfo.workspaceSlot)]

                let rootCostDec = acc.rootCostUSD.toDecimal()
                let subagentCostDec = acc.subagentCostUSD.toDecimal()
                let totalSessionCost = acc.subagentCostUSD.isZero
                    ? rootCostDec
                    : (rootCostDec + subagentCostDec)
                let requestCount = acc.rootRequestCount + acc.subagentRequestCount

                let startedAt: Date? = acc.hasTimestamp ? Date(timeIntervalSinceReferenceDate: acc.startedAtRef) : nil
                let lastActivityAt: Date? = acc.hasTimestamp ? Date(timeIntervalSinceReferenceDate: acc.lastActivityAtRef) : nil
                let activeDuration: TimeInterval = acc.hasTimestamp ? max(0, acc.lastActivityAtRef - acc.startedAtRef) : 0

                let sessionCacheHitRate: Double? = acc.cacheEligiblePromptTokens > 0
                    ? Double(acc.cacheEligibleReadTokens) / Double(acc.cacheEligiblePromptTokens)
                    : nil

                let totalCostDouble = UsageAggregator.decimalToDouble(totalSessionCost)
                let rootCostDouble = acc.subagentCostUSD.isZero
                    ? totalCostDouble
                    : UsageAggregator.decimalToDouble(rootCostDec)
                let subagentCostDouble = acc.subagentCostUSD.isZero
                    ? 0.0
                    : UsageAggregator.decimalToDouble(subagentCostDec)
                let subagentCostShare: Double = totalCostDouble > 0
                    ? min(max(subagentCostDouble / totalCostDouble, 0.0), 1.0)
                    : 0.0
                let amplificationRatio: Double? = rootCostDouble > 0
                    ? (totalCostDouble / rootCostDouble)
                    : nil

                let orderedModels = acc.orderedModels(totalCost: totalSessionCost, catalogs: catalogs)
                let primaryModelFamilyID = orderedModels.first.map { catalogs.models[Int($0.modelSlot)].canonicalFamilyID } ?? "unknown"
                let primaryModelName = orderedModels.first.map { catalogs.displayNames[Int($0.displaySlot)] } ?? "Unknown"
                let modelsUsed = orderedModels.map { catalogs.displayNames[Int($0.displaySlot)] }

                let sortedSubagents: [UsageSubagentNode]
                var subagentNameByConvID: [String: String]? = nil
                if acc.subagentLocalIndices.isEmpty {
                    sortedSubagents = []
                } else {
                    var nameMap: [String: String] = [:]
                    nameMap.reserveCapacity(acc.subagentLocalIndices.count)
                    sortedSubagents = acc.subagentLocalIndices
                        .map { localIdx -> UsageSubagentNode in
                            let sub = subagents[Int(localIdx)]
                            let subInfo = catalogs.subagents[Int(sub.subagentSlot)]
                            nameMap[subInfo.conversationID] = subInfo.agentName
                            let subCacheHit: Double? = sub.cacheEligiblePromptTokens > 0
                                ? Double(sub.cacheEligibleReadTokens) / Double(sub.cacheEligiblePromptTokens)
                                : nil
                            let subCostDec = sub.totalCostUSD.toDecimal()
                            let subModels = sub.orderedModels(totalCost: subCostDec, catalogs: catalogs)
                                .map { catalogs.displayNames[Int($0.displaySlot)] }
                            return UsageSubagentNode(
                                conversationID: subInfo.conversationID,
                                agentName: subInfo.agentName,
                                nestingDepth: subInfo.nestingDepth,
                                requestCount: sub.requestCount,
                                totalTokens: sub.totalTokens,
                                totalCostUSD: subCostDec,
                                cacheHitRate: subCacheHit,
                                modelsUsed: subModels
                            )
                        }
                        .sorted { lhs, rhs in
                            if lhs.totalCostUSD != rhs.totalCostUSD {
                                return lhs.totalCostUSD > rhs.totalCostUSD
                            }
                            if lhs.totalTokens != rhs.totalTokens {
                                return lhs.totalTokens > rhs.totalTokens
                            }
                            if lhs.nestingDepth != rhs.nestingDepth {
                                return lhs.nestingDepth < rhs.nestingDepth
                            }
                            return lhs.conversationID < rhs.conversationID
                        }
                    subagentNameByConvID = nameMap
                }

                // Materialize `stepTrajectory` directly in chronological order (reverse of newest-first `stepRecordIndices`)
                // with inline monotonicity check -> zero `.reversed()` copy and zero `.sorted()` in 99.99% of sessions!
                let stepCount = acc.stepRecordIndices.count
                var sortedSteps: [UsageSessionStepPoint] = []
                sortedSteps.reserveCapacity(stepCount)
                var isChronologicallySorted = true
                var idxPos = stepCount - 1
                while idxPos >= 0 {
                    let rec = requests[Int(acc.stepRecordIndices[idxPos])]
                    let convID = rec.turnKey.conversationID
                    let isSub = (convID != sessionInfo.rootConversationID)
                    let stepPoint = UsageSessionStepPoint(
                        conversationID: convID,
                        stepIndex: rec.turnKey.stepIndex,
                        timestamp: rec.timestamp,
                        totalPromptTokens: rec.totalPromptTokens,
                        outputTokens: rec.outputTokens,
                        costUSD: rec.costBreakdown.totalUSD ?? .zero,
                        cacheHitRate: rec.cacheHitRate,
                        usedAboveThreshold: rec.costBreakdown.usedAboveThresholdRates,
                        modelDisplayName: rec.displayName,
                        isSubagent: isSub,
                        agentName: isSub ? subagentNameByConvID?[convID] : nil
                    )
                    if isChronologicallySorted, let prev = sortedSteps.last {
                        if UsageAggregator.isStepChronologicallyBefore(stepPoint, prev) {
                            isChronologicallySorted = false
                        }
                    }
                    sortedSteps.append(stepPoint)
                    idxPos -= 1
                }
                if !isChronologicallySorted {
                    sortedSteps.sort(by: UsageAggregator.isStepChronologicallyBefore)
                }
                let firstLongContextStepIndex: Int? = acc.longContextRequestCount > 0
                    ? sortedSteps.first(where: \.usedAboveThreshold)?.stepIndex
                    : nil

                let resolvedSurface = ConversationTreeResolver.resolveSurface(
                    metaSurface: sessionInfo.metaClientSurface,
                    rootVotes: acc.rootSurfaceVotes,
                    allVotes: acc.allSurfaceVotes
                )

                let sessionCostAnatomy = UsageCostAnatomy(
                    freshInputTokens: acc.freshInputTokens,
                    freshInputCostUSD: acc.freshInputCostUSD.toDecimal(),
                    cacheReadTokens: acc.cacheReadTokens,
                    cacheReadCostUSD: acc.cacheReadCostUSD.toDecimal(),
                    cacheWriteTokens: acc.cacheWriteTokens,
                    cacheWriteCostUSD: acc.cacheWriteCostUSD.toDecimal(),
                    outputTokens: acc.totalOutputTokens,
                    outputCostUSD: acc.outputCostUSD.toDecimal(),
                    thinkingTokens: acc.totalThinkingTokens,
                    pricedFreshInputTokens: acc.pricedFreshInputTokens,
                    pricedCacheReadTokens: acc.pricedCacheReadTokens,
                    pricedCacheWriteTokens: acc.pricedCacheWriteTokens,
                    pricedOutputTokens: acc.pricedOutputTokens,
                    pricedThinkingTokens: acc.pricedThinkingTokens,
                    pricedRequestCount: acc.pricedRequestCount,
                    unpricedRequestCount: acc.unpricedRequestCount
                )
                let sessionModelBreakdown = acc.orderedModelSlices(
                    totalCost: totalSessionCost,
                    totalCostDouble: totalCostDouble,
                    catalogs: catalogs
                )

                totalSubagentCount += sortedSubagents.count
                let sessionTree = UsageSessionTreeSummary(
                    rootConversationID: sessionInfo.rootConversationID,
                    title: sessionInfo.title,
                    workspaceName: wsInfo.displayName,
                    workspacePath: wsInfo.canonicalPath,
                    clientSurface: resolvedSurface,
                    startedAt: startedAt,
                    lastActivityAt: lastActivityAt,
                    activeDurationSeconds: activeDuration,
                    requestCount: requestCount,
                    rootRequestCount: acc.rootRequestCount,
                    subagentCount: sortedSubagents.count,
                    subagentRequestCount: acc.subagentRequestCount,
                    totalTokens: acc.totalTokens,
                    totalPromptTokens: acc.totalPromptTokens,
                    totalOutputTokens: acc.totalOutputTokens,
                    totalThinkingTokens: acc.totalThinkingTokens,
                    cacheHitRate: sessionCacheHitRate,
                    totalCostUSD: totalSessionCost,
                    rootCostUSD: rootCostDec,
                    subagentCostUSD: subagentCostDec,
                    subagentCostShare: subagentCostShare,
                    subagentAmplificationRatio: amplificationRatio,
                    longContextRequestCount: acc.longContextRequestCount,
                    firstLongContextStepIndex: firstLongContextStepIndex,
                    maxPromptTokens: acc.maxPromptTokens,
                    primaryModelFamilyID: primaryModelFamilyID,
                    primaryModelName: primaryModelName,
                    modelsUsed: modelsUsed,
                    subagents: sortedSubagents,
                    stepTrajectory: sortedSteps,
                    costAnatomy: sessionCostAnatomy,
                    modelBreakdown: sessionModelBreakdown,
                    cacheWriteTokens: acc.cacheWriteTokens,
                    freshInputTokens: acc.freshInputTokens,
                    thinkingTokens: acc.totalThinkingTokens,
                    pricedRequestCount: acc.pricedRequestCount
                )
                finalizedSessions.append(sessionTree)

                let rawWsSlot = Int(sessionInfo.workspaceSlot)
                var wsLocal = Int(workspaceSlotToLocal[rawWsSlot])
                if wsLocal < 0 {
                    wsLocal = workspaceAccumulators.count
                    workspaceSlotToLocal[rawWsSlot] = Int32(wsLocal)
                    workspaceAccumulators.append(WorkspaceAccumulator(workspaceSlot: sessionInfo.workspaceSlot))
                }
                workspaceAccumulators[wsLocal].appendSession(
                    subagentCount: sortedSubagents.count,
                    requestCount: requestCount,
                    longContextRequestCount: acc.longContextRequestCount,
                    pricedRequestCount: acc.pricedRequestCount,
                    unpricedRequestCount: acc.unpricedRequestCount,
                    totalTokens: acc.totalTokens,
                    rootCost: acc.rootCostUSD,
                    subagentCost: acc.subagentCostUSD,
                    cacheNetSavings: acc.cacheNetSavingsUSD,
                    cacheEligibleRead: acc.cacheEligibleReadTokens,
                    cacheEligiblePrompt: acc.cacheEligiblePromptTokens,
                    orderedModels: orderedModels,
                    catalogs: catalogs
                )
            }

            // Finalize FinOps summary with explicit UsagePricingCoverageState & C5/C7/B6 metrics
            let pricingCoverage = UsagePricingCoverageState.derive(
                pricedCount: pricedRequests,
                unpricedCount: unpricedRequests
            )
            let visibleOutputTokens = max(Int64(0), totalOutputTokens - totalThinkingTokens)
            let thinkingShareOfOutput: Double? = (thinkingReportedRequestCount > 0 && totalOutputTokens > 0)
                ? min(1.0, max(0.0, Double(totalThinkingTokens) / Double(totalOutputTokens)))
                : nil
            let longContextRequestShare: Double = totalRequests > 0
                ? Double(longContextRequestCount) / Double(totalRequests)
                : 0.0
            let freshInputDec = freshInputUSD.toDecimal()
            let outputDec = outputUSD.toDecimal()
            let cacheReadDec = cacheReadUSD.toDecimal()
            let cacheWriteDec = cacheWriteUSD.toDecimal()
            let totalCacheWriteTokensAll = UsageTokenLimits.saturatingAdd(totalCacheWrite5mTokens, totalCacheWrite1hTokens)
            let pricedCacheWriteTokensAll = UsageTokenLimits.saturatingAdd(pricedCacheWrite5mTokens, pricedCacheWrite1hTokens)

            finalizedSessions.sort { lhs, rhs in
                if lhs.totalCostUSD != rhs.totalCostUSD {
                    return lhs.totalCostUSD > rhs.totalCostUSD
                }
                if lhs.totalTokens != rhs.totalTokens {
                    return lhs.totalTokens > rhs.totalTokens
                }
                switch (lhs.lastActivityAt, rhs.lastActivityAt) {
                case (.some(let l), .some(let r)) where l != r:
                    return l > r
                case (.some, .none):
                    return true
                case (.none, .some):
                    return false
                default:
                    return lhs.rootConversationID < rhs.rootConversationID
                }
            }

            let overallTotalCostDouble = UsageAggregator.decimalToDouble(totalCostUSD)
            let overallRootCostDouble = UsageAggregator.decimalToDouble(totalRootCostSum.toDecimal())
            let overallSubagentCostDouble = UsageAggregator.decimalToDouble(totalSubagentCostSum.toDecimal())
            let windowSubagentCostShare: Double = overallTotalCostDouble > 0
                ? min(max(overallSubagentCostDouble / overallTotalCostDouble, 0.0), 1.0)
                : 0.0
            let windowSubagentAmpRatio: Double? = overallRootCostDouble > 0
                ? (overallTotalCostDouble / overallRootCostDouble)
                : nil

            var maxPromptTokensWindow: Int64 = 0
            var peakPromptSessionID: String? = nil
            for sess in finalizedSessions where sess.maxPromptTokens > maxPromptTokensWindow {
                maxPromptTokensWindow = sess.maxPromptTokens
                peakPromptSessionID = sess.rootConversationID
            }

            let finOps = UsageFinOpsSummary(
                cacheNetSavingsUSD: totalCacheNetSavingsSum.toDecimal(),
                longContextSurchargeUSD: longContextSurchargeUSD.toDecimal(),
                longContextRequestCount: longContextRequestCount,
                longContextRequestShare: longContextRequestShare,
                thinkingTokens: totalThinkingTokens,
                visibleOutputTokens: visibleOutputTokens,
                thinkingShareOfOutput: thinkingShareOfOutput,
                freshInputUSD: freshInputDec,
                outputUSD: outputDec,
                cacheReadUSD: cacheReadDec,
                cacheWriteUSD: cacheWriteDec,
                pricingCoverage: pricingCoverage,
                maxPromptTokens: maxPromptTokensWindow,
                peakPromptSessionID: peakPromptSessionID,
                totalSubagentCount: totalSubagentCount,
                subagentCostShare: windowSubagentCostShare,
                subagentAmplificationRatio: windowSubagentAmpRatio,
                thinkingReportedRequestCount: thinkingReportedRequestCount,
                pricedRequestCount: pricedRequests,
                unpricedRequestCount: unpricedRequests
            )
            let costAnatomy = UsageCostAnatomy(
                freshInputTokens: totalInputTokens,
                freshInputCostUSD: freshInputDec,
                cacheReadTokens: totalCacheReadTokens,
                cacheReadCostUSD: cacheReadDec,
                cacheWriteTokens: totalCacheWriteTokensAll,
                cacheWriteCostUSD: cacheWriteDec,
                outputTokens: totalOutputTokens,
                outputCostUSD: outputDec,
                thinkingTokens: totalThinkingTokens,
                pricedFreshInputTokens: pricedInputTokens,
                pricedCacheReadTokens: pricedCacheReadTokens,
                pricedCacheWriteTokens: pricedCacheWriteTokensAll,
                pricedOutputTokens: pricedOutputTokens,
                pricedThinkingTokens: pricedThinkingTokens,
                pricedRequestCount: pricedRequests,
                unpricedRequestCount: unpricedRequests
            )

            let finalizedWorkspaces: [UsageWorkspaceSummary] = workspaceAccumulators
                .map { ws -> UsageWorkspaceSummary in
                    let wsInfo = catalogs.workspaces[Int(ws.workspaceSlot)]
                    let wsCacheHit: Double? = ws.cacheEligiblePromptTokens > 0
                        ? Double(ws.cacheEligibleReadTokens) / Double(ws.cacheEligiblePromptTokens)
                        : nil
                    let wsTotalCost = ws.totalCostUSD.toDecimal()
                    let wsCostDouble = UsageAggregator.decimalToDouble(wsTotalCost)
                    let costShare: Double = overallTotalCostDouble > 0
                        ? min(max(wsCostDouble / overallTotalCostDouble, 0.0), 1.0)
                        : 0.0
                    let topModelName = ws.topModelDisplayName(catalogs: catalogs)
                    return UsageWorkspaceSummary(
                        workspaceID: wsInfo.workspaceID,
                        displayName: wsInfo.displayName,
                        canonicalPath: wsInfo.canonicalPath,
                        isUnassigned: wsInfo.isUnassigned,
                        sessionCount: ws.sessionCount,
                        subagentCount: ws.subagentCount,
                        requestCount: ws.requestCount,
                        totalTokens: ws.totalTokens,
                        totalCostUSD: wsTotalCost,
                        cacheHitRate: wsCacheHit,
                        cacheNetSavingsUSD: ws.cacheNetSavingsUSD.toDecimal(),
                        topModelName: topModelName,
                        costShare: costShare,
                        longContextRequestCount: ws.longContextRequestCount,
                        pricedRequestCount: ws.pricedRequestCount,
                        unpricedRequestCount: ws.unpricedRequestCount
                    )
                }
                .sorted { lhs, rhs in
                    // Unassigned workspace ALWAYS sorts last.
                    if lhs.isUnassigned != rhs.isUnassigned {
                        return !lhs.isUnassigned
                    }
                    if lhs.totalCostUSD != rhs.totalCostUSD {
                        return lhs.totalCostUSD > rhs.totalCostUSD
                    }
                    if lhs.totalTokens != rhs.totalTokens {
                        return lhs.totalTokens > rhs.totalTokens
                    }
                    let nameCmp = lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName)
                    if nameCmp != .orderedSame {
                        return nameCmp == .orderedAscending
                    }
                    return lhs.workspaceID < rhs.workspaceID
                }

            let sessionScatterPoints = UsageAggregator.buildSessionScatterPoints(from: finalizedSessions)

            // Finalize Priority 2: Effort Tiers
            let totalTokensAll: Int64 = {
                let promptA = UsageTokenLimits.saturatingAdd(totalInputTokens, totalCacheReadTokens)
                let promptB = UsageTokenLimits.saturatingAdd(totalCacheWrite5mTokens, totalCacheWrite1hTokens)
                let prompt = UsageTokenLimits.saturatingAdd(promptA, promptB)
                return UsageTokenLimits.saturatingAdd(prompt, totalOutputTokens)
            }()
            var effortTiers: [UsageEffortSummary] = []
            effortTiers.reserveCapacity(5)
            for slot in 0..<5 {
                let acc = effortBuckets[slot]
                guard acc.requestCount > 0 else { continue }
                let tier = UsageEffortTier.fromSlotIndex(UInt8(slot))
                let costDec = acc.totalCostUSD.toDecimal()
                let costDouble = UsageAggregator.decimalToDouble(costDec)
                let costShare: Double = overallTotalCostDouble > 0
                    ? min(max(costDouble / overallTotalCostDouble, 0.0), 1.0)
                    : 0.0
                let tokenShare: Double = totalTokensAll > 0
                    ? min(max(Double(acc.totalTokens) / Double(totalTokensAll), 0.0), 1.0)
                    : 0.0
                let thinkingShare: Double? = (acc.thinkingReportedRequestCount > 0 && acc.outputTokens > 0)
                    ? min(1.0, max(0.0, Double(acc.thinkingTokens) / Double(acc.outputTokens)))
                    : nil
                effortTiers.append(
                    UsageEffortSummary(
                        tier: tier,
                        requestCount: acc.requestCount,
                        totalTokens: acc.totalTokens,
                        inputTokens: acc.inputTokens,
                        outputTokens: acc.outputTokens,
                        thinkingTokens: acc.thinkingTokens,
                        cacheReadTokens: acc.cacheReadTokens,
                        cacheWriteTokens: acc.cacheWriteTokens,
                        estimatedCostUSD: costDec,
                        cacheNetSavingsUSD: acc.cacheNetSavingsUSD.toDecimal(),
                        costShare: costShare,
                        tokenShare: tokenShare,
                        thinkingShareOfOutput: thinkingShare,
                        longContextRequestCount: acc.longContextRequestCount,
                        hasPricedTurns: acc.pricedRequestCount > 0,
                        thinkingReportedRequestCount: acc.thinkingReportedRequestCount
                    )
                )
            }
            effortTiers.sort { lhs, rhs in
                if lhs.estimatedCostUSD != rhs.estimatedCostUSD {
                    return lhs.estimatedCostUSD > rhs.estimatedCostUSD
                }
                if lhs.totalTokens != rhs.totalTokens {
                    return lhs.totalTokens > rhs.totalTokens
                }
                return lhs.tier.slotIndex < rhs.tier.slotIndex
            }

            // Finalize Priority 2: Client Surfaces (.unknown ALWAYS last)
            var surfaceSessionCounts = [Int](repeating: 0, count: 5)
            for mask in sessionSurfaceMasks where mask != 0 {
                for slot in 0..<5 where (mask & (UInt8(1) << slot)) != 0 {
                    surfaceSessionCounts[slot] += 1
                }
            }
            var surfaceSubagentCounts = [Int](repeating: 0, count: 5)
            for mask in subagentSurfaceMasks where mask != 0 {
                for slot in 0..<5 where (mask & (UInt8(1) << slot)) != 0 {
                    surfaceSubagentCounts[slot] += 1
                }
            }

            var clientSurfaces: [UsageClientSurfaceSummary] = []
            clientSurfaces.reserveCapacity(5)
            for slot in 0..<5 {
                let acc = surfaceBuckets[slot]
                guard acc.requestCount > 0 else { continue }
                let surface = UsageAggregator.surfaceFromSlotIndex(UInt8(slot))
                let costDec = acc.totalCostUSD.toDecimal()
                let costDouble = UsageAggregator.decimalToDouble(costDec)
                let costShare: Double = overallTotalCostDouble > 0
                    ? min(max(costDouble / overallTotalCostDouble, 0.0), 1.0)
                    : 0.0
                let tokenShare: Double = totalTokensAll > 0
                    ? min(max(Double(acc.totalTokens) / Double(totalTokensAll), 0.0), 1.0)
                    : 0.0
                let thinkingShare: Double? = (acc.thinkingReportedRequestCount > 0 && acc.outputTokens > 0)
                    ? min(1.0, max(0.0, Double(acc.thinkingTokens) / Double(acc.outputTokens)))
                    : nil
                clientSurfaces.append(
                    UsageClientSurfaceSummary(
                        surface: surface,
                        requestCount: acc.requestCount,
                        totalTokens: acc.totalTokens,
                        inputTokens: acc.inputTokens,
                        outputTokens: acc.outputTokens,
                        thinkingTokens: acc.thinkingTokens,
                        cacheReadTokens: acc.cacheReadTokens,
                        cacheWriteTokens: acc.cacheWriteTokens,
                        estimatedCostUSD: costDec,
                        cacheNetSavingsUSD: acc.cacheNetSavingsUSD.toDecimal(),
                        costShare: costShare,
                        tokenShare: tokenShare,
                        thinkingShareOfOutput: thinkingShare,
                        longContextRequestCount: acc.longContextRequestCount,
                        hasPricedTurns: acc.pricedRequestCount > 0,
                        sessionCount: surfaceSessionCounts[slot],
                        subagentCount: surfaceSubagentCounts[slot],
                        thinkingReportedRequestCount: acc.thinkingReportedRequestCount,
                        pricedRequestCount: acc.pricedRequestCount,
                        unpricedRequestCount: acc.unpricedRequestCount
                    )
                )
            }
            clientSurfaces.sort { lhs, rhs in
                let lhsUnknown = (lhs.surface == .unknown)
                let rhsUnknown = (rhs.surface == .unknown)
                if lhsUnknown != rhsUnknown {
                    return !lhsUnknown
                }
                if lhs.estimatedCostUSD != rhs.estimatedCostUSD {
                    return lhs.estimatedCostUSD > rhs.estimatedCostUSD
                }
                if lhs.totalTokens != rhs.totalTokens {
                    return lhs.totalTokens > rhs.totalTokens
                }
                return lhs.surface.rawValue < rhs.surface.rawValue
            }

            // Finalize Priority 2: 7×24 Activity Matrix (always 168 cells, Mon=0...Sun=6 × Hour=0...23)
            let activityMatrix = UsageAggregator.buildActivityMatrix(
                matrixCells: matrixCells,
                timestampedTurnCount: timestampedTurnCount,
                cutoffDate: cutoffDate,
                now: now,
                calendar: catalogs.calendar
            )

            // Finalize Priority 2: 24-Week Calendar Heatmap (always 168 cells, Mon...Sun)
            let calendarHeatmap = UsageAggregator.buildCalendarHeatmap(
                days: days,
                dayCatalog: catalogs.days,
                cutoffDate: cutoffDate,
                referenceNow: now,
                calendar: catalogs.calendar,
                previousHeatmap: previousCalendarHeatmap
            )

            let historicalRhythm: UsageHistoricalRhythmSnapshot
            if let precomputedHistoricalRhythm {
                historicalRhythm = precomputedHistoricalRhythm
            } else {
                let bounds: WindowBoundsInfo
                if let windowEndExclusive, let cutoffDate {
                    bounds = WindowBoundsInfo.from(
                        interval: DateInterval(start: cutoffDate, end: max(cutoffDate.addingTimeInterval(1), windowEndExclusive)),
                        calendar: catalogs.calendar
                    )
                } else {
                    bounds = WindowBoundsInfo.from(cutoffDate: cutoffDate, now: now, calendar: catalogs.calendar)
                }
                historicalRhythm = UsageAggregator.buildHistoricalRhythm(
                    matrixCells: catalogs.allHistoryMatrixCells,
                    days: catalogs.allHistoryDays,
                    timestampedTurnCount: catalogs.allHistoryTimestampedTurnCount,
                    windowBounds: bounds,
                    basePairs: catalogs.baseWeekdayHourPairs,
                    referenceNow: now,
                    calendar: catalogs.calendar
                )
            }

            // Finalize Priority 2: Passive Rolling 5h Burn Rate (precomputed O(1) across ranges)
            let rolling5hBurnRate: UsageBurnRateState
            let rolling5hBurnRateDetail: UsageBurnRateDetail
            if let precomputedBurnRate, let precomputedBurnRateDetail {
                rolling5hBurnRate = precomputedBurnRate
                rolling5hBurnRateDetail = precomputedBurnRateDetail
            } else {
                let computed = UsageAggregator.computeRolling5hBurnRateWithDetail(now: now, epochHours: catalogs.epochHours)
                rolling5hBurnRate = computed.state
                rolling5hBurnRateDetail = computed.detail
            }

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
                requests: requests,
                finOps: finOps,
                costAnatomy: costAnatomy,
                sessionTrees: finalizedSessions,
                workspaces: finalizedWorkspaces,
                sessionScatterPoints: sessionScatterPoints,
                effortTiers: effortTiers,
                clientSurfaces: clientSurfaces,
                activityMatrix: activityMatrix,
                calendarHeatmap: calendarHeatmap,
                historicalRhythm: historicalRhythm,
                rolling5hBurnRate: rolling5hBurnRate,
                rolling5hBurnRateDetail: rolling5hBurnRateDetail,
                metadataAvailability: catalogs.metadataAvailability
            )
        }
    }

    /// Filters session trees to those with at least one step falling inside `focusedBucketInterval` (C6).
    /// Never fabricates cross-bucket session cost splits.
    public static func filterSessionTrees(
        _ sessions: [UsageSessionTreeSummary],
        focusedBucketInterval interval: DateInterval?
    ) -> [UsageSessionTreeSummary] {
        guard let interval else { return sessions }
        return sessions.filter { session in
            session.stepTrajectory.contains { step in
                guard let ts = step.timestamp else { return false }
                return ts >= interval.start && ts < interval.end
            }
        }
    }

    /// Filters session scatter points to sessions whose `stepTrajectory` overlaps `focusedBucketInterval` (C6).
    public static func filterSessionScatterPoints(
        _ points: [UsageScatterPoint],
        sessions: [UsageSessionTreeSummary],
        focusedBucketInterval interval: DateInterval?
    ) -> [UsageScatterPoint] {
        guard let interval else { return points }
        var activeSessionIDs: Set<String> = []
        activeSessionIDs.reserveCapacity(sessions.count)
        for session in sessions {
            let overlaps = session.stepTrajectory.contains { step in
                guard let ts = step.timestamp else { return false }
                return ts >= interval.start && ts < interval.end
            }
            if overlaps {
                activeSessionIDs.insert(session.rootConversationID)
            }
        }
        return points.filter { activeSessionIDs.contains($0.conversationID) }
    }

    /// Filters and deterministically sorts per-request telemetry records across multi-dimensional scopes (B8).
    /// When `requests` is already in `.timeDescending` order (as emitted by `aggregate`),
    /// `.timeDescending` queries perform a single O(N) pass with zero re-sorting.
    public static func filterAndSortRequests(
        _ requests: [UsageRequestRecord],
        modelFamilyID: String? = nil,
        timingFilter: UsageRequestTimingFilter = .all,
        sortKey: UsageRequestSortKey = .timeDescending,
        assumePreSortedByTimeDescending: Bool = true,
        focusedBucketInterval: DateInterval? = nil,
        heatmapDrillFilter: UsageHeatmapDrillFilter? = nil,
        diagnosticFilter: UsageRequestDiagnosticFilter = .all,
        requestAttributionFilter: UsageRequestAttributionFilter? = nil,
        searchQuery: String? = nil,
        conversationMetadata: [String: UsageConversationMetadata] = [:],
        calendar: Calendar = .current
    ) -> [UsageRequestRecord] {
        guard !requests.isEmpty else { return [] }

        let normalizedQuery: String? = {
            guard let trimmed = searchQuery?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !trimmed.isEmpty else {
                return nil
            }
            return trimmed.lowercased()
        }()

        let hasFilter = (modelFamilyID != nil)
            || (timingFilter != .all)
            || (focusedBucketInterval != nil)
            || (heatmapDrillFilter != nil)
            || (diagnosticFilter != .all)
            || (requestAttributionFilter != nil)
            || (normalizedQuery != nil)

        if sortKey == .timeDescending && assumePreSortedByTimeDescending {
            if !hasFilter {
                return requests
            }
            var dayKeyCache = heatmapDrillFilter != nil ? DayKeyCache(calendar: calendar) : nil
            var bucket: [UsageRequestRecord] = []
            // Timed-only without a model filter often matches a large share of records; avoid repeated reallocations.
            bucket.reserveCapacity(modelFamilyID == nil ? requests.count : min(requests.count, 1_024))
            for record in requests {
                if !matchesRequestFilters(
                    record,
                    modelFamilyID: modelFamilyID,
                    timingFilter: timingFilter,
                    focusedBucketInterval: focusedBucketInterval,
                    heatmapDrillFilter: heatmapDrillFilter,
                    diagnosticFilter: diagnosticFilter,
                    requestAttributionFilter: requestAttributionFilter,
                    normalizedQuery: normalizedQuery,
                    conversationMetadata: conversationMetadata,
                    dayKeyCache: &dayKeyCache
                ) {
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
            focusedBucketInterval: focusedBucketInterval,
            heatmapDrillFilter: heatmapDrillFilter,
            diagnosticFilter: diagnosticFilter,
            requestAttributionFilter: requestAttributionFilter,
            normalizedQuery: normalizedQuery,
            conversationMetadata: conversationMetadata,
            calendar: calendar,
            by: sortKey
        )
    }

    @inline(__always)
    private static func matchesRequestFilters(
        _ record: UsageRequestRecord,
        modelFamilyID: String?,
        timingFilter: UsageRequestTimingFilter,
        focusedBucketInterval: DateInterval?,
        heatmapDrillFilter: UsageHeatmapDrillFilter?,
        diagnosticFilter: UsageRequestDiagnosticFilter,
        requestAttributionFilter: UsageRequestAttributionFilter?,
        normalizedQuery: String?,
        conversationMetadata: [String: UsageConversationMetadata],
        dayKeyCache: inout DayKeyCache?
    ) -> Bool {
        if let modelFamilyID, record.canonicalFamilyID != modelFamilyID {
            return false
        }
        if timingFilter == .timedOnly && record.primaryTokensPerSecond == nil {
            return false
        }
        if let focusedBucketInterval {
            guard let ts = record.timestamp,
                  ts >= focusedBucketInterval.start,
                  ts < focusedBucketInterval.end else {
                return false
            }
        }
        if let heatmapDrillFilter {
            guard let ts = record.timestamp else { return false }
            let info = dayKeyCache!.dayAndHourInfo(for: ts)
            switch heatmapDrillFilter {
            case .calendarDay(let dayKey):
                if info.dayKey != dayKey { return false }
            case .weekdayHourPair(let weekday, let hourPairStart):
                if Int(info.weekdayMon0) != weekday { return false }
                if info.hourOfDay < hourPairStart || info.hourOfDay >= hourPairStart + 2 { return false }
            }
        }
        switch diagnosticFilter {
        case .all:
            break
        case .longContext:
            if !record.costBreakdown.usedAboveThresholdRates
                && !UsageDiagnosticThresholds.isLongContext(totalPromptTokens: record.totalPromptTokens) {
                return false
            }
        case .lowCache:
            if !UsageDiagnosticThresholds.isLowCache(cacheHitRate: record.cacheHitRate) {
                return false
            }
        case .highThinking:
            if !UsageDiagnosticThresholds.isHighThinking(thinkingTokens: record.thinkingTokens, outputTokens: record.outputTokens) {
                return false
            }
        case .unpriced:
            if record.isPriced {
                return false
            }
        }
        if let requestAttributionFilter {
            switch requestAttributionFilter {
            case .modelFamily(let famID):
                if record.canonicalFamilyID != famID { return false }
            case .effortTier(let tier):
                if record.effortTier != tier { return false }
            case .clientSurface(let surface):
                let effective: UsageClientSurface = {
                    if let s = record.clientSurface, s != .unknown { return s }
                    return conversationMetadata[record.turnKey.conversationID]?.clientSurface ?? .unknown
                }()
                if effective != surface { return false }
            }
        }
        if let normalizedQuery {
            let convID = record.turnKey.conversationID
            let meta = conversationMetadata[convID]
            var hit = record.displayName.lowercased().contains(normalizedQuery)
                || record.effectiveDisplayModelID.lowercased().contains(normalizedQuery)
                || record.rawModelID.lowercased().contains(normalizedQuery)
                || record.canonicalFamilyID.lowercased().contains(normalizedQuery)
                || convID.lowercased().contains(normalizedQuery)
                || (meta?.title?.lowercased().contains(normalizedQuery) ?? false)
                || (meta?.workspaceURI?.lowercased().contains(normalizedQuery) ?? false)
                || (record.responseID?.lowercased().contains(normalizedQuery) ?? false)
            if !hit {
                var visited: Set<String> = [convID]
                var parentID = meta?.parentConversationID
                var depth = 0
                while let currentParentID = parentID,
                      depth < UsageAggregator.maxParentTraversalDepth,
                      visited.insert(currentParentID).inserted {
                    let parentMeta = conversationMetadata[currentParentID]
                    if currentParentID.lowercased().contains(normalizedQuery)
                        || (parentMeta?.title?.lowercased().contains(normalizedQuery) ?? false)
                        || (parentMeta?.workspaceURI?.lowercased().contains(normalizedQuery) ?? false) {
                        hit = true
                        break
                    }
                    parentID = parentMeta?.parentConversationID
                    depth += 1
                }
            }
            if !hit { return false }
        }
        return true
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
        let tierRank: UInt8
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
        focusedBucketInterval: DateInterval? = nil,
        heatmapDrillFilter: UsageHeatmapDrillFilter? = nil,
        diagnosticFilter: UsageRequestDiagnosticFilter = .all,
        requestAttributionFilter: UsageRequestAttributionFilter? = nil,
        normalizedQuery: String? = nil,
        conversationMetadata: [String: UsageConversationMetadata] = [:],
        calendar: Calendar = .current,
        by sortKey: UsageRequestSortKey
    ) -> [UsageRequestRecord] {
        let estimatedCapacity = (modelFamilyID == nil && timingFilter == .all)
            ? requests.count
            : (modelFamilyID == nil ? requests.count : min(requests.count, 1_024))

        var dayKeyCache = heatmapDrillFilter != nil ? DayKeyCache(calendar: calendar) : nil

        @inline(__always)
        func matches(_ record: UsageRequestRecord) -> Bool {
            matchesRequestFilters(
                record,
                modelFamilyID: modelFamilyID,
                timingFilter: timingFilter,
                focusedBucketInterval: focusedBucketInterval,
                heatmapDrillFilter: heatmapDrillFilter,
                diagnosticFilter: diagnosticFilter,
                requestAttributionFilter: requestAttributionFilter,
                normalizedQuery: normalizedQuery,
                conversationMetadata: conversationMetadata,
                dayKeyCache: &dayKeyCache
            )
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
                let tierRank: UInt8
                switch sortKey {
                case .decodeSpeedDescending:
                    metric = rec.decodeTokensPerSecond
                    tierRank = metric != nil ? 2 : 0
                case .estimatedSpeedDescending:
                    // Two-tier dimensional sort: pure `.exactDecode` always precedes `.bufferedE2E`,
                    // preventing apples-to-oranges interleaving of decode speed and E2E speed.
                    metric = rec.primaryTokensPerSecond
                    switch rec.speedMeasurementKind {
                    case .exactDecode: tierRank = 2
                    case .bufferedE2E: tierRank = 1
                    case .unmeasured: tierRank = 0
                    }
                default:
                    metric = rec.cacheHitRate
                    tierRank = metric != nil ? 2 : 0
                }
                let ts = rec.timestamp
                keys.append(
                    DoubleMetricSortKey(
                        primary: metric ?? 0,
                        timestamp: ts?.timeIntervalSinceReferenceDate ?? 0,
                        index: idx,
                        tierRank: tierRank,
                        hasPrimary: metric != nil,
                        hasTimestamp: ts != nil
                    )
                )
            }
            keys.sort { lhs, rhs in
                if lhs.tierRank != rhs.tierRank {
                    return lhs.tierRank > rhs.tierRank
                }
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
                        tierRank: metricInt != nil ? 2 : 0,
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
                let lhsRank: UInt8 = lhs.decodeTokensPerSecond != nil ? 2 : (lhs.e2eTokensPerSecond != nil ? 1 : 0)
                let rhsRank: UInt8 = rhs.decodeTokensPerSecond != nil ? 2 : (rhs.e2eTokensPerSecond != nil ? 1 : 0)
                if lhsRank != rhsRank {
                    return lhsRank > rhsRank
                }
                if let cmp = compareOptionalDescending(lhs.primaryTokensPerSecond, rhs.primaryTokensPerSecond) {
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

    /// Exact median of floating-point samples (`nil` when empty).
    public static func exactMedian(ofDoubles samples: [Double]) -> Double? {
        var work = samples
        return exactMedianInPlace(&work)
    }

    /// Zero-copy in-place exact median of floating-point samples (`nil` when empty).
    private static func exactMedianInPlace(_ work: inout [Double]) -> Double? {
        let count = work.count
        guard count > 0 else { return nil }
        if count == 1 {
            return work[0]
        }
        if count == 2 {
            return (work[0] + work[1]) / 2.0
        }
        if count <= 32 {
            work.sort()
            if count % 2 == 1 {
                return work[count / 2]
            }
            return (work[(count / 2) - 1] + work[count / 2]) / 2.0
        }

        let upperIdx = count / 2
        quickselect3Way(&work, targetIndex: upperIdx)
        let upper = work[upperIdx]
        if count % 2 == 1 {
            return upper
        }
        var lower = work[0]
        for i in 1..<upperIdx {
            let v = work[i]
            if v > lower {
                lower = v
            }
        }
        return (lower + upper) / 2.0
    }

    private static func quickselect3Way<T: Comparable>(_ values: inout [T], targetIndex: Int) {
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
            let pivot: T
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
        if candidate.rawModelID != existing.rawModelID {
            return candidate.rawModelID > existing.rawModelID
        }
        let candHasSurface = (candidate.clientSurface != nil && candidate.clientSurface != .unknown)
        let existHasSurface = (existing.clientSurface != nil && existing.clientSurface != .unknown)
        if candHasSurface != existHasSurface {
            return candHasSurface
        }
        return false
    }

    // MARK: - Conversation Tree, Workspace Normalization & Scatter Plot Builders

    /// Normalizes a raw `file://` URI or POSIX path into a canonical path, clean display name,
    /// and flags temporary Antigravity Swarm worktree paths so they never fragment project stats.
    public static func normalizeWorkspaceURI(
        _ rawURI: String?
    ) -> (canonicalPath: String, displayName: String, isTemporaryWorktree: Bool)? {
        guard let trimmed = rawURI?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }

        var path: String
        if trimmed.lowercased().hasPrefix("file://") {
            if let url = URL(string: trimmed), url.isFileURL, !url.path.isEmpty {
                path = url.path
            } else {
                var stripped = String(trimmed.dropFirst("file://".count))
                if stripped.lowercased().hasPrefix("localhost/") {
                    stripped = String(stripped.dropFirst("localhost".count))
                }
                path = stripped.removingPercentEncoding ?? stripped
            }
        } else {
            path = trimmed
        }

        while path.count > 1 && path.hasSuffix("/") {
            path.removeLast()
        }
        guard !path.isEmpty, path != "/" else {
            return nil
        }

        let lowered = path.lowercased()
        let isTemporaryWorktree = lowered.contains("/.gemini/antigravity/worktrees/")
            || lowered.contains("/.gemini/antigravity-cli/worktrees/")
            || lowered.contains("/.gemini/antigravity-ide/worktrees/")
            || lowered.contains("/.gemini/antigravity-acp/worktrees/")
            || lowered.hasSuffix("/.gemini/antigravity/worktrees")
            || lowered.hasSuffix("/.gemini/antigravity-cli/worktrees")
            || lowered.hasSuffix("/.gemini/antigravity-ide/worktrees")
            || lowered.hasSuffix("/.gemini/antigravity-acp/worktrees")

        let displayName = URL(fileURLWithPath: path).lastPathComponent
        guard !displayName.isEmpty, displayName != "/" else {
            return nil
        }
        return (canonicalPath: path, displayName: displayName, isTemporaryWorktree: isTemporaryWorktree)
    }

    /// Resolves the root ancestor conversation ID for `conversationID` with deterministic cycle guard
    /// and bounded traversal (`maxDepth`, default 16).
    public static func resolveRootConversationID(
        for conversationID: String,
        metadata: [String: UsageConversationMetadata],
        maxDepth: Int = maxParentTraversalDepth
    ) -> (rootConversationID: String, effectiveDepth: Int) {
        let clampedMaxDepth = max(1, maxDepth)
        var path: [String] = [conversationID]
        var visitedIndex: [String: Int] = [conversationID: 0]
        var current = conversationID
        var hops = 0

        while hops < clampedMaxDepth {
            guard let rawParent = metadata[current]?.parentConversationID?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawParent.isEmpty else {
                break
            }
            if let cycleStart = visitedIndex[rawParent] {
                let canonicalRoot = path[cycleStart...].min() ?? rawParent
                let depth = (conversationID == canonicalRoot)
                    ? 0
                    : max(1, metadata[conversationID]?.nestingDepth ?? hops)
                return (canonicalRoot, depth)
            }
            visitedIndex[rawParent] = path.count
            path.append(rawParent)
            current = rawParent
            hops += 1
        }

        let metaDepth = metadata[conversationID]?.nestingDepth ?? 0
        let effectiveDepth = (current == conversationID) ? 0 : max(hops, metaDepth)
        return (current, effectiveDepth)
    }

    /// Generates Usage × Cost scatter points at `.session` granularity with deterministic outlier tagging.
    /// Excludes completely unpriced sessions (`pricedRequestCount == 0`, C8).
    public static func buildSessionScatterPoints(
        from sessions: [UsageSessionTreeSummary]
    ) -> [UsageScatterPoint] {
        guard !sessions.isEmpty else { return [] }
        let drafts: [ScatterDraft] = sessions.compactMap { session in
            guard session.pricedRequestCount > 0, session.totalTokens > 0 else {
                return nil
            }
            let costDouble = decimalToDouble(session.totalCostUSD)
            let blended: Double? = session.totalTokens > 0
                ? (costDouble / (Double(session.totalTokens) / 1_000_000.0))
                : nil
            let subtitle: String = {
                if session.subagentCount > 0 {
                    return "\(session.workspaceName) · \(session.primaryModelName) · \(session.subagentCount) subagents"
                }
                return "\(session.workspaceName) · \(session.primaryModelName)"
            }()
            return ScatterDraft(
                id: "session:\(session.rootConversationID)",
                granularity: .session,
                label: session.title,
                subtitle: subtitle,
                primaryModelFamilyID: session.primaryModelFamilyID,
                primaryModelName: session.primaryModelName,
                requestCount: max(1, session.requestCount),
                totalTokens: session.totalTokens,
                outputTokens: session.totalOutputTokens,
                totalPromptTokens: session.totalPromptTokens,
                totalCostUSD: costDouble,
                blendedUSDPerMillionTokens: blended,
                cacheHitRate: session.cacheHitRate,
                usedAboveThreshold: session.longContextRequestCount > 0,
                timestamp: session.lastActivityAt ?? session.startedAt,
                conversationID: session.rootConversationID,
                stepIndex: session.firstLongContextStepIndex
            )
        }
        return classifyScatterOutliers(drafts)
    }

    /// Generates Usage × Cost scatter points at `.request` granularity (one point per priced, non-empty request)
    /// with deterministic statistical outlier tagging and optional outlier-preserving downsampling.
    public static func buildRequestScatterPoints(
        from requests: [UsageRequestRecord],
        sessionTrees: [UsageSessionTreeSummary] = [],
        metadataByConversationID: [String: UsageConversationMetadata] = [:],
        limit: Int? = nil
    ) -> [UsageScatterPoint] {
        guard !requests.isEmpty else { return [] }

        var contextByConvID: [String: (title: String, workspaceName: String, agentName: String?)] = [:]
        contextByConvID.reserveCapacity(sessionTrees.count * 2)
        for tree in sessionTrees {
            contextByConvID[tree.rootConversationID] = (tree.title, tree.workspaceName, nil)
            for sub in tree.subagents {
                contextByConvID[sub.conversationID] = (tree.title, tree.workspaceName, sub.agentName)
            }
        }

        var drafts: [ScatterDraft] = []
        drafts.reserveCapacity(requests.count)
        for record in requests {
            guard record.isPriced, record.totalTokens > 0, let costUSD = record.totalCostUSD else {
                continue
            }
            let costDouble = decimalToDouble(costUSD)
            let blended: Double? = record.totalTokens > 0
                ? (costDouble / (Double(record.totalTokens) / 1_000_000.0))
                : nil
            let convID = record.turnKey.conversationID
            let label: String
            let subtitle: String
            if let ctx = contextByConvID[convID] {
                if let agent = ctx.agentName {
                    label = "\(agent) · \(record.displayName)"
                    subtitle = "\(ctx.workspaceName) · \(ctx.title) · Step #\(record.turnKey.stepIndex)"
                } else {
                    label = "\(record.displayName) · Step #\(record.turnKey.stepIndex)"
                    subtitle = "\(ctx.workspaceName) · \(ctx.title)"
                }
            } else if let meta = metadataByConversationID[convID] {
                let title = meta.title ?? fallbackSessionTitle(for: convID)
                let wsName = normalizeWorkspaceURI(meta.workspaceURI).flatMap { $0.isTemporaryWorktree ? nil : $0.displayName }
                    ?? unassignedWorkspaceDisplayName
                label = "\(record.displayName) · Step #\(record.turnKey.stepIndex)"
                subtitle = "\(wsName) · \(title)"
            } else {
                label = "\(record.displayName) · Step #\(record.turnKey.stepIndex)"
                subtitle = "Step #\(record.turnKey.stepIndex)"
            }
            drafts.append(
                ScatterDraft(
                    id: "req:\(convID)#\(record.turnKey.stepIndex)",
                    granularity: .request,
                    label: label,
                    subtitle: subtitle,
                    primaryModelFamilyID: record.canonicalFamilyID,
                    primaryModelName: record.displayName,
                    requestCount: 1,
                    totalTokens: record.totalTokens,
                    outputTokens: record.outputTokens,
                    totalPromptTokens: record.totalPromptTokens,
                    totalCostUSD: costDouble,
                    blendedUSDPerMillionTokens: blended,
                    cacheHitRate: record.cacheHitRate,
                    usedAboveThreshold: record.costBreakdown.usedAboveThresholdRates,
                    timestamp: record.timestamp,
                    conversationID: convID,
                    stepIndex: record.turnKey.stepIndex
                )
            )
        }

        let classified = classifyScatterOutliers(drafts)
        if let limit, limit > 0, classified.count > limit {
            return downsampleScatterPoints(classified, limit: limit)
        }
        return classified
    }

    /// Deterministically downsamples scatter points to at most `limit` while preserving ALL outliers first.
    public static func downsampleScatterPoints(
        _ points: [UsageScatterPoint],
        limit: Int
    ) -> [UsageScatterPoint] {
        guard limit > 0, points.count > limit else { return points }

        let outliers = points.filter(\.isOutlier).sorted { lhs, rhs in
            if lhs.totalCostUSD != rhs.totalCostUSD { return lhs.totalCostUSD > rhs.totalCostUSD }
            return lhs.id < rhs.id
        }
        if outliers.count >= limit {
            return Array(outliers.prefix(limit))
        }

        let normals = points.filter { !$0.isOutlier }
        let remainingBudget = limit - outliers.count
        var result: [UsageScatterPoint] = []
        result.reserveCapacity(limit)
        result.append(contentsOf: outliers)

        if normals.count <= remainingBudget {
            result.append(contentsOf: normals)
            return result
        }

        // Deterministic even-stride selection across remaining points
        let step = Double(normals.count) / Double(remainingBudget)
        var pickedIndices: Set<Int> = []
        pickedIndices.reserveCapacity(remainingBudget)
        for i in 0..<remainingBudget {
            let idx = min(normals.count - 1, Int((Double(i) * step).rounded(.down)))
            if pickedIndices.insert(idx).inserted {
                result.append(normals[idx])
            }
        }
        if result.count < limit {
            for idx in normals.indices where !pickedIndices.contains(idx) {
                result.append(normals[idx])
                if result.count == limit { break }
            }
        }
        return result
    }

    private struct ScatterDraft {
        let id: String
        let granularity: UsageScatterGranularity
        let label: String
        let subtitle: String?
        let primaryModelFamilyID: String
        let primaryModelName: String
        let requestCount: Int
        let totalTokens: Int64
        let outputTokens: Int64
        let totalPromptTokens: Int64
        let totalCostUSD: Double
        let blendedUSDPerMillionTokens: Double?
        let cacheHitRate: Double?
        let usedAboveThreshold: Bool
        let timestamp: Date?
        let conversationID: String
        let stepIndex: Int?
    }

    private static func classifyScatterOutliers(_ drafts: [ScatterDraft]) -> [UsageScatterPoint] {
        guard !drafts.isEmpty else { return [] }

        var positiveCosts: [Double] = []
        var positiveRates: [Double] = []
        positiveCosts.reserveCapacity(drafts.count)
        positiveRates.reserveCapacity(drafts.count)

        for d in drafts where d.totalCostUSD > 0 && d.totalTokens > 0 {
            positiveCosts.append(d.totalCostUSD)
            if let rate = d.blendedUSDPerMillionTokens, rate > 0 {
                positiveRates.append(rate)
            }
        }
        positiveCosts.sort()
        positiveRates.sort()

        let hasPeerStats = positiveCosts.count >= 4 && positiveRates.count >= 4
        let costQ1 = percentile(positiveCosts, q: 0.25)
        let costMedian = percentile(positiveCosts, q: 0.50)
        let costQ3 = percentile(positiveCosts, q: 0.75)
        let costIQR = max(0, costQ3 - costQ1)
        let costFence = costIQR > 0 ? (costQ3 + 1.5 * costIQR) : (costMedian * 2.5)

        let rateQ1 = percentile(positiveRates, q: 0.25)
        let rateMedian = percentile(positiveRates, q: 0.50)
        let rateQ3 = percentile(positiveRates, q: 0.75)
        let rateIQR = max(0, rateQ3 - rateQ1)
        let rateFence = rateIQR > 0 ? (rateQ3 + 1.5 * rateIQR) : (rateMedian * 2.0)

        return drafts.map { d in
            let reason: UsageScatterOutlierReason?
            if d.totalCostUSD > 0 && d.totalTokens > 0 {
                if d.usedAboveThreshold {
                    if (d.cacheHitRate ?? 0.0) < 0.65 {
                        reason = .longContextSurcharge
                    } else if hasPeerStats && (d.totalCostUSD > costFence || (d.blendedUSDPerMillionTokens ?? 0) > rateFence) {
                        reason = .longContextSurcharge
                    } else {
                        reason = nil
                    }
                } else if hasPeerStats {
                    if let blended = d.blendedUSDPerMillionTokens, blended > rateFence && blended > rateMedian * 1.35 {
                        if let hit = d.cacheHitRate, hit < 0.35 {
                            reason = .lowCacheEfficiency
                        } else if blended > rateMedian * 1.5 {
                            reason = .highBlendedRate
                        } else {
                            reason = nil
                        }
                    } else if d.totalCostUSD > costFence && d.totalCostUSD > costMedian * 2.0 {
                        reason = .highAbsoluteCost
                    } else {
                        reason = nil
                    }
                } else {
                    reason = nil
                }
            } else {
                reason = nil
            }

            return UsageScatterPoint(
                id: d.id,
                granularity: d.granularity,
                label: d.label,
                subtitle: d.subtitle,
                primaryModelFamilyID: d.primaryModelFamilyID,
                primaryModelName: d.primaryModelName,
                requestCount: d.requestCount,
                totalTokens: d.totalTokens,
                outputTokens: d.outputTokens,
                totalPromptTokens: d.totalPromptTokens,
                totalCostUSD: d.totalCostUSD,
                blendedUSDPerMillionTokens: d.blendedUSDPerMillionTokens,
                cacheHitRate: d.cacheHitRate,
                usedAboveThreshold: d.usedAboveThreshold,
                isOutlier: reason != nil,
                outlierReason: reason,
                timestamp: d.timestamp,
                conversationID: d.conversationID,
                stepIndex: d.stepIndex
            )
        }
    }

    private static func percentile(_ sorted: [Double], q: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        if sorted.count == 1 { return sorted[0] }
        let clampedQ = min(max(q, 0.0), 1.0)
        let pos = clampedQ * Double(sorted.count - 1)
        let lower = Int(pos.rounded(.down))
        let upper = Int(pos.rounded(.up))
        if lower == upper { return sorted[lower] }
        let frac = pos - Double(lower)
        return sorted[lower] + (sorted[upper] - sorted[lower]) * frac
    }

    @inline(__always)
    internal static func isStepChronologicallyBefore(
        _ lhs: UsageSessionStepPoint,
        _ rhs: UsageSessionStepPoint
    ) -> Bool {
        switch (lhs.timestamp, rhs.timestamp) {
        case (.some(let l), .some(let r)) where l != r:
            return l < r
        case (.some, .none):
            return true
        case (.none, .some):
            return false
        default:
            if lhs.isSubagent != rhs.isSubagent {
                return !lhs.isSubagent
            }
            if lhs.conversationID != rhs.conversationID {
                return lhs.conversationID < rhs.conversationID
            }
            return lhs.stepIndex < rhs.stepIndex
        }
    }

    /// Allocation-free pure-Swift `Decimal -> Double` conversion avoiding Objective-C `NSDecimalNumber` boxing.
    @inline(__always)
    internal static func decimalToDouble(_ value: Decimal) -> Double {
        if value.isNaN || value.isZero { return 0.0 }
        let length = Int(value._length)
        if length == 0 { return 0.0 }
        let m = value._mantissa
        var acc: Double = 0.0
        switch length {
        case 8: acc = acc * 65536.0 + Double(m.7); fallthrough
        case 7: acc = acc * 65536.0 + Double(m.6); fallthrough
        case 6: acc = acc * 65536.0 + Double(m.5); fallthrough
        case 5: acc = acc * 65536.0 + Double(m.4); fallthrough
        case 4: acc = acc * 65536.0 + Double(m.3); fallthrough
        case 3: acc = acc * 65536.0 + Double(m.2); fallthrough
        case 2: acc = acc * 65536.0 + Double(m.1); fallthrough
        case 1: acc = acc * 65536.0 + Double(m.0)
        default:
            return 0.0
        }
        let scaled = acc * pow(10.0, Double(value._exponent))
        guard scaled.isFinite else { return 0.0 }
        return value._isNegative != 0 ? -scaled : scaled
    }

    internal static func fallbackSessionTitle(for conversationID: String) -> String {
        let trimmed = conversationID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "Session" }
        let short = trimmed.count > 12 ? String(trimmed.prefix(8)) : trimmed
        return "Session \(short)"
    }

    internal static func fallbackSubagentName(for conversationID: String) -> String {
        let trimmed = conversationID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "Subagent" }
        let short = trimmed.count > 12 ? String(trimmed.prefix(8)) : trimmed
        return "Subagent \(short)"
    }

    internal struct ConversationTreeResolver: Sendable {
        struct ResolvedConversation: Sendable {
            let rootConversationID: String
            let effectiveDepth: Int
            let subagentName: String?
        }

        struct ResolvedRootInfo: Sendable {
            let title: String
            let workspaceID: String
            let workspaceDisplayName: String
            let workspaceCanonicalPath: String?
            let isUnassigned: Bool
            let clientSurface: UsageClientSurface
        }

        private struct CanonicalWorkspace: Sendable {
            let workspaceID: String
            let displayName: String
            let canonicalPath: String
        }

        let hasConversationMetadata: Bool
        private let metadataByID: [String: UsageConversationMetadata]
        private let resolvedByConvID: [String: ResolvedConversation]
        private let canonicalWorkspaceByRootID: [String: CanonicalWorkspace]

        init(metadata: [String: UsageConversationMetadata]) {
            self.hasConversationMetadata = !metadata.isEmpty
            self.metadataByID = metadata

            guard !metadata.isEmpty else {
                self.resolvedByConvID = [:]
                self.canonicalWorkspaceByRootID = [:]
                return
            }

            var resolved: [String: ResolvedConversation] = [:]
            resolved.reserveCapacity(metadata.count)
            var workspaceCandidatesByRoot: [String: [(depth: Int, ws: CanonicalWorkspace)]] = [:]

            for (convID, meta) in metadata {
                let (rootID, depth) = UsageAggregator.resolveRootConversationID(
                    for: convID,
                    metadata: metadata,
                    maxDepth: UsageAggregator.maxParentTraversalDepth
                )
                let agentName: String? = {
                    if let name = meta.agentName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
                        return name
                    }
                    if convID != rootID,
                       let title = meta.title?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !title.isEmpty {
                        return title
                    }
                    return nil
                }()
                resolved[convID] = ResolvedConversation(
                    rootConversationID: rootID,
                    effectiveDepth: depth,
                    subagentName: agentName
                )

                if let norm = UsageAggregator.normalizeWorkspaceURI(meta.workspaceURI), !norm.isTemporaryWorktree {
                    let candidateDepth = (convID == rootID) ? 0 : max(1, depth)
                    workspaceCandidatesByRoot[rootID, default: []].append(
                        (
                            depth: candidateDepth,
                            ws: CanonicalWorkspace(
                                workspaceID: norm.canonicalPath,
                                displayName: norm.displayName,
                                canonicalPath: norm.canonicalPath
                            )
                        )
                    )
                }
            }

            var canonicalByRoot: [String: CanonicalWorkspace] = [:]
            canonicalByRoot.reserveCapacity(workspaceCandidatesByRoot.count)
            for (rootID, candidates) in workspaceCandidatesByRoot {
                if let best = candidates.min(by: { lhs, rhs in
                    if lhs.depth != rhs.depth { return lhs.depth < rhs.depth }
                    return lhs.ws.canonicalPath < rhs.ws.canonicalPath
                }) {
                    canonicalByRoot[rootID] = best.ws
                }
            }

            self.resolvedByConvID = resolved
            self.canonicalWorkspaceByRootID = canonicalByRoot
        }

        func resolveConversation(_ conversationID: String) -> ResolvedConversation {
            if let cached = resolvedByConvID[conversationID] {
                return cached
            }
            return ResolvedConversation(
                rootConversationID: conversationID,
                effectiveDepth: 0,
                subagentName: nil
            )
        }

        func clientSurface(for conversationID: String, rootConversationID: String) -> UsageClientSurface {
            if let direct = metadataByID[conversationID]?.clientSurface, direct != .unknown {
                return direct
            }
            if rootConversationID != conversationID,
               let root = metadataByID[rootConversationID]?.clientSurface,
               root != .unknown {
                return root
            }
            return .unknown
        }

        struct StaticRootInfo: Sendable {
            let title: String
            let workspaceID: String
            let workspaceDisplayName: String
            let workspaceCanonicalPath: String?
            let isUnassigned: Bool
            let metaClientSurface: UsageClientSurface
        }

        typealias SurfaceVotes = (antigravity: Int32, cli: Int32, ide: Int32, acp: Int32)

        func staticRootInfo(for rootConversationID: String) -> StaticRootInfo {
            let rootMeta = metadataByID[rootConversationID]
            let title: String = {
                if let t = rootMeta?.title?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
                    return t
                }
                return UsageAggregator.fallbackSessionTitle(for: rootConversationID)
            }()

            let workspaceID: String
            let workspaceDisplayName: String
            let workspaceCanonicalPath: String?
            let isUnassigned: Bool
            if let ws = canonicalWorkspaceByRootID[rootConversationID] {
                workspaceID = ws.workspaceID
                workspaceDisplayName = ws.displayName
                workspaceCanonicalPath = ws.canonicalPath
                isUnassigned = false
            } else {
                workspaceID = UsageAggregator.unassignedWorkspaceID
                workspaceDisplayName = UsageAggregator.unassignedWorkspaceDisplayName
                workspaceCanonicalPath = nil
                isUnassigned = true
            }

            return StaticRootInfo(
                title: title,
                workspaceID: workspaceID,
                workspaceDisplayName: workspaceDisplayName,
                workspaceCanonicalPath: workspaceCanonicalPath,
                isUnassigned: isUnassigned,
                metaClientSurface: rootMeta?.clientSurface ?? .unknown
            )
        }

        static func resolveSurface(
            metaSurface: UsageClientSurface,
            rootVotes: SurfaceVotes,
            allVotes: SurfaceVotes
        ) -> UsageClientSurface {
            if metaSurface != .unknown {
                return metaSurface
            }
            if let votedRoot = dominantSurface(from: rootVotes) {
                return votedRoot
            }
            if let votedAll = dominantSurface(from: allVotes) {
                return votedAll
            }
            return .unknown
        }

        private static func dominantSurface(from votes: SurfaceVotes) -> UsageClientSurface? {
            // Tie-break lexicographically by rawValue:
            // "antigravity" < "antigravity-acp" < "antigravity-cli" < "antigravity-ide"
            var bestSurface: UsageClientSurface? = nil
            var bestCount: Int32 = 0
            if votes.antigravity > bestCount {
                bestCount = votes.antigravity
                bestSurface = .antigravity
            }
            if votes.acp > bestCount {
                bestCount = votes.acp
                bestSurface = .antigravityACP
            }
            if votes.cli > bestCount {
                bestCount = votes.cli
                bestSurface = .antigravityCLI
            }
            if votes.ide > bestCount {
                bestSurface = .antigravityIDE
            }
            return bestSurface
        }
    }

    private static func summarizeProvenance(
        pricedCount: Int,
        tierMask: UInt8
    ) -> CostProvenance {
        guard pricedCount > 0, tierMask != 0 else {
            return .unpriced
        }
        if (tierMask & 1) != 0 { return .priced(.modelsDev) }
        if (tierMask & 2) != 0 { return .priced(.liteLLM) }
        if (tierMask & 4) != 0 { return .priced(.bundled) }
        if (tierMask & 8) != 0 { return .priced(.rateSchedule) }
        return .unpriced
    }

    /// DST-exact and timezone-exact per-pass calendar day & hour interval cache.
    /// Eliminates redundant ICU `Calendar.dateComponents` / `startOfDay` calls across thousands of turns
    /// sharing the same local calendar days while preserving exact 23h/25h DST day boundaries.
    internal struct DayKeyCache: Sendable {
        struct DayAndHourInfo: Sendable {
            let dayKey: String
            let dayStart: Date
            let civilDayNumber: Int64
            let weekdayMon0: UInt8
            let hourKey: String
            let hourStart: Date
            let hourOfDay: Int
        }

        private struct DayInterval: Sendable {
            let start: Date
            let end: Date
            let dayKey: String
            let civilDayNumber: Int64
            let weekdayMon0: UInt8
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
                var canonicalStart = hourInterval.start
                let resolvedHour = calendar.component(.hour, from: canonicalStart)
                // On 25-hour DST fall-back days, the repeated local hour occurs twice (e.g. 01:00 MDT & 01:00 MST).
                // Canonicalize `hourStart` to the earlier occurrence so `hourKey -> hourStart` is 100%
                // permutation-invariant and window-cutoff-invariant across `UsagePreparedIndex` and direct `aggregate`.
                let oneHourEarlier = canonicalStart.addingTimeInterval(-3_600.0)
                if oneHourEarlier >= interval.start,
                   calendar.component(.hour, from: oneHourEarlier) == resolvedHour {
                    canonicalStart = oneHourEarlier
                }
                hourStart = canonicalStart
                hourOfDay = resolvedHour
            } else {
                let offset = Int(date.timeIntervalSince(interval.start) / 3_600.0)
                let clamped = min(max(offset, 0), 23)
                hourOfDay = clamped
                hourStart = interval.start.addingTimeInterval(Double(clamped) * 3_600.0)
            }
            let hourKey = UsageAggregator.formatISOHourKey(dayKey: interval.dayKey, hourOfDay: hourOfDay)
            return DayAndHourInfo(
                dayKey: interval.dayKey,
                dayStart: interval.start,
                civilDayNumber: interval.civilDayNumber,
                weekdayMon0: interval.weekdayMon0,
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
            let civilDay = UsageAggregator.unixDaysFromCivilDate(year: year, month: month, day: day)
            let weekdayMon0 = UInt8(UsageAggregator.weekdayMon0FromUnixDays(civilDay))
            let key = UsageAggregator.formatISODate(year: year, month: month, day: day)
            let isStandard = abs(end.timeIntervalSince(start) - 86_400.0) < 0.5

            let newInterval = DayInterval(
                start: start,
                end: end,
                dayKey: key,
                civilDayNumber: civilDay,
                weekdayMon0: weekdayMon0,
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

    @inline(__always)
    private static func formatISODate(year: Int, month: Int, day: Int) -> String {
        guard year >= 0 && year <= 9999 && month >= 1 && month <= 12 && day >= 1 && day <= 31 else {
            return "\(padded4(year))-\(padded2(month))-\(padded2(day))"
        }
        return String(unsafeUninitializedCapacity: 10) { buffer in
            let zero: UInt8 = 48
            buffer[0] = zero &+ UInt8(year / 1000)
            buffer[1] = zero &+ UInt8((year / 100) % 10)
            buffer[2] = zero &+ UInt8((year / 10) % 10)
            buffer[3] = zero &+ UInt8(year % 10)
            buffer[4] = 45
            buffer[5] = zero &+ UInt8(month / 10)
            buffer[6] = zero &+ UInt8(month % 10)
            buffer[7] = 45
            buffer[8] = zero &+ UInt8(day / 10)
            buffer[9] = zero &+ UInt8(day % 10)
            return 10
        }
    }

    @inline(__always)
    private static func formatISOHourKey(dayKey: String, hourOfDay: Int) -> String {
        guard dayKey.utf8.count == 10 && hourOfDay >= 0 && hourOfDay <= 23 else {
            return "\(dayKey)T\(padded2(hourOfDay))"
        }
        return String(unsafeUninitializedCapacity: 13) { buffer in
            var idx = 0
            for byte in dayKey.utf8 {
                buffer[idx] = byte
                idx += 1
            }
            buffer[10] = 84
            buffer[11] = 48 &+ UInt8(hourOfDay / 10)
            buffer[12] = 48 &+ UInt8(hourOfDay % 10)
            return 13
        }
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

    internal struct ModelLookupCacheKey: Hashable, Sendable {
        let rawModelID: String
        let displayLabel: String?
    }

    internal struct CachedModelResolution: Sendable {
        let normalized: NormalizedModelID
        let preparedPricing: PricingCatalog.PreparedModelPricing?
        let defaultDisplayName: String
        let displayModelID: String
        let supportsCaching: Bool
        let effortTier: UsageEffortTier
    }

    internal struct ModelAccumulator {
        let modelSlot: Int32
        var minResolvedDisplaySlot: Int32 = -1
        var minResolvedProviderSlot: Int32 = -1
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
        var estSpeedSampleCount: Int = 0
        var ttftSamples: [Int64] = []
        var totalCostUSD = FastDecimalSum()
        var pricedRequestCount: Int = 0
        var unpricedRequestCount: Int = 0
        var tierMask: UInt8 = 0
        var hasLatestPricedTimestamp: Bool = false
        var latestPricedTimestampRef: Double = 0.0

        mutating func appendRow(
            _ row: PreparedTurnRow,
            rare: RareTurnDecimals?,
            catalogs: SlotCatalogs
        ) {
            requestCount += 1
            inputTokens = UsageTokenLimits.saturatingAdd(inputTokens, row.inputTokens)
            outputTokens = UsageTokenLimits.saturatingAdd(outputTokens, row.outputTokens)
            thinkingTokens = UsageTokenLimits.saturatingAdd(thinkingTokens, row.thinkingTokens)
            cacheReadTokens = UsageTokenLimits.saturatingAdd(cacheReadTokens, row.cacheReadTokens)
            cacheWrite5mTokens = UsageTokenLimits.saturatingAdd(cacheWrite5mTokens, row.cacheWrite5mTokens)
            cacheWrite1hTokens = UsageTokenLimits.saturatingAdd(cacheWrite1hTokens, row.cacheWrite1hTokens)
            if row.cacheReadTokens > 0 || row.cacheWrite5mTokens > 0 || row.cacheWrite1hTokens > 0 {
                hasCacheActivity = true
            }
            if row.hasExplicitCacheFields {
                hasExplicitCacheFields = true
            }
            let streamingMs = row.qualifiedStreamingMs
            let ttft = row.ttftMs
            if streamingMs >= 0 {
                let decodeSteps = max(0, row.outputTokens - 1)
                decodeOutputSum = UsageTokenLimits.saturatingAdd(decodeOutputSum, decodeSteps)
                decodeStreamingMsSum = UsageTokenLimits.saturatingAdd(decodeStreamingMsSum, streamingMs)
                speedSampleCount += 1
            }
            let e2eTotalMs = row.qualifiedE2EDurationMs
            if e2eTotalMs > 0 {
                e2eOutputSum = UsageTokenLimits.saturatingAdd(e2eOutputSum, row.outputTokens)
                e2eTotalMsSum = UsageTokenLimits.saturatingAdd(e2eTotalMsSum, e2eTotalMs)
                estSpeedSampleCount += 1
            }
            if ttft >= 0 {
                ttftSamples.append(ttft)
            }
            if row.isPriced && row.pricingTierBit != 0 {
                if let rare {
                    totalCostUSD.addExact(rare.totalUSD)
                } else {
                    totalCostUSD.addPico(row.totalCostPico)
                }
                pricedRequestCount += 1
                tierMask |= row.pricingTierBit
                if row.hasTimestamp {
                    if !hasLatestPricedTimestamp || row.timestampRef > latestPricedTimestampRef {
                        hasLatestPricedTimestamp = true
                        latestPricedTimestampRef = row.timestampRef
                    }
                }
                let dSlot = row.resolvedDisplaySlot
                if dSlot >= 0 && dSlot != minResolvedDisplaySlot {
                    if minResolvedDisplaySlot < 0
                        || catalogs.displayNames[Int(dSlot)] < catalogs.displayNames[Int(minResolvedDisplaySlot)] {
                        minResolvedDisplaySlot = dSlot
                    }
                }
                let pSlot = row.resolvedProviderSlot
                if pSlot >= 0 && pSlot != minResolvedProviderSlot {
                    if minResolvedProviderSlot < 0
                        || catalogs.providerIDs[Int(pSlot)] < catalogs.providerIDs[Int(minResolvedProviderSlot)] {
                        minResolvedProviderSlot = pSlot
                    }
                }
            } else {
                unpricedRequestCount += 1
            }
        }
    }

    internal struct DailyAccumulator {
        let daySlot: Int32
        var requestCount: Int = 0
        var inputTokens: Int64 = 0
        var outputTokens: Int64 = 0
        var cacheReadTokens: Int64 = 0
        var cacheWriteTokens: Int64 = 0
        var totalTokens: Int64 = 0
        var totalCostUSD = FastDecimalSum()
        var pricedRequestCount: Int = 0
        var unpricedRequestCount: Int = 0
        var longContextRequestCount: Int = 0

        @inline(__always)
        mutating func appendRow(
            _ row: PreparedTurnRow,
            turnCacheWrite: Int64,
            rare: RareTurnDecimals?
        ) {
            requestCount += 1
            inputTokens = UsageTokenLimits.saturatingAdd(inputTokens, row.inputTokens)
            outputTokens = UsageTokenLimits.saturatingAdd(outputTokens, row.outputTokens)
            cacheReadTokens = UsageTokenLimits.saturatingAdd(cacheReadTokens, row.cacheReadTokens)
            cacheWriteTokens = UsageTokenLimits.saturatingAdd(cacheWriteTokens, turnCacheWrite)
            totalTokens = UsageTokenLimits.saturatingAdd(totalTokens, row.totalTokens)
            if row.usedAboveThreshold || UsageDiagnosticThresholds.isLongContext(totalPromptTokens: row.totalPromptTokens) {
                longContextRequestCount += 1
            }
            if row.isPriced {
                if let rare {
                    totalCostUSD.addExact(rare.totalUSD)
                } else {
                    totalCostUSD.addPico(row.totalCostPico)
                }
                pricedRequestCount += 1
            } else {
                unpricedRequestCount += 1
            }
        }
    }

    internal struct HourlyAccumulator {
        let hourSlot: Int32
        var requestCount: Int = 0
        var inputTokens: Int64 = 0
        var outputTokens: Int64 = 0
        var cacheReadTokens: Int64 = 0
        var cacheWriteTokens: Int64 = 0
        var totalTokens: Int64 = 0
        var totalCostUSD = FastDecimalSum()
        var pricedRequestCount: Int = 0
        var unpricedRequestCount: Int = 0
        var longContextRequestCount: Int = 0

        @inline(__always)
        mutating func appendRow(
            _ row: PreparedTurnRow,
            turnCacheWrite: Int64,
            rare: RareTurnDecimals?
        ) {
            requestCount += 1
            inputTokens = UsageTokenLimits.saturatingAdd(inputTokens, row.inputTokens)
            outputTokens = UsageTokenLimits.saturatingAdd(outputTokens, row.outputTokens)
            cacheReadTokens = UsageTokenLimits.saturatingAdd(cacheReadTokens, row.cacheReadTokens)
            cacheWriteTokens = UsageTokenLimits.saturatingAdd(cacheWriteTokens, turnCacheWrite)
            totalTokens = UsageTokenLimits.saturatingAdd(totalTokens, row.totalTokens)
            if row.usedAboveThreshold || UsageDiagnosticThresholds.isLongContext(totalPromptTokens: row.totalPromptTokens) {
                longContextRequestCount += 1
            }
            if row.isPriced {
                if let rare {
                    totalCostUSD.addExact(rare.totalUSD)
                } else {
                    totalCostUSD.addPico(row.totalCostPico)
                }
                pricedRequestCount += 1
            } else {
                unpricedRequestCount += 1
            }
        }
    }

    internal struct SlotModelTally {
        let modelSlot: Int32
        var displaySlot: Int32
        var cost: FastDecimalSum
        var tokens: Int64
    }

    internal struct FinalizedSlotModelTally {
        let modelSlot: Int32
        let displaySlot: Int32
        let cost: Decimal
        let costSum: FastDecimalSum
        let tokens: Int64
    }

    internal struct SubagentAccumulator {
        let subagentSlot: Int32
        var requestCount: Int = 0
        var totalTokens: Int64 = 0
        var totalCostUSD = FastDecimalSum()
        var cacheEligibleReadTokens: Int64 = 0
        var cacheEligiblePromptTokens: Int64 = 0
        var primaryModelSlot: Int32 = -1
        var primaryDisplaySlot: Int32 = -1
        var hasMultipleModels: Bool = false
        var multiModels: [SlotModelTally] = []

        mutating func appendRow(
            _ row: PreparedTurnRow,
            rare: RareTurnDecimals?,
            catalogs: SlotCatalogs
        ) {
            recordModelUsage(row: row, rare: rare, catalogs: catalogs)
            requestCount += 1
            totalTokens = UsageTokenLimits.saturatingAdd(totalTokens, row.totalTokens)
            if row.isPriced {
                if let rare {
                    totalCostUSD.addExact(rare.totalUSD)
                } else {
                    totalCostUSD.addPico(row.totalCostPico)
                }
            }
            if row.hasCacheHitRate {
                cacheEligibleReadTokens = UsageTokenLimits.saturatingAdd(cacheEligibleReadTokens, row.cacheReadTokens)
                cacheEligiblePromptTokens = UsageTokenLimits.saturatingAdd(cacheEligiblePromptTokens, row.totalPromptTokens)
            }
        }

        private mutating func recordModelUsage(
            row: PreparedTurnRow,
            rare: RareTurnDecimals?,
            catalogs: SlotCatalogs
        ) {
            let mSlot = row.modelSlot
            let dSlot = row.requestDisplaySlot
            if !hasMultipleModels {
                if primaryModelSlot < 0 {
                    primaryModelSlot = mSlot
                    primaryDisplaySlot = dSlot
                    return
                }
                if primaryModelSlot == mSlot {
                    if dSlot != primaryDisplaySlot
                        && catalogs.displayNames[Int(dSlot)] < catalogs.displayNames[Int(primaryDisplaySlot)] {
                        primaryDisplaySlot = dSlot
                    }
                    return
                }
                hasMultipleModels = true
                multiModels.append(
                    SlotModelTally(
                        modelSlot: primaryModelSlot,
                        displaySlot: primaryDisplaySlot,
                        cost: totalCostUSD,
                        tokens: totalTokens
                    )
                )
            }
            for i in multiModels.indices {
                if multiModels[i].modelSlot == mSlot {
                    if row.isPriced {
                        if let rare {
                            multiModels[i].cost.addExact(rare.totalUSD)
                        } else {
                            multiModels[i].cost.addPico(row.totalCostPico)
                        }
                    }
                    multiModels[i].tokens = UsageTokenLimits.saturatingAdd(multiModels[i].tokens, row.totalTokens)
                    if dSlot != multiModels[i].displaySlot
                        && catalogs.displayNames[Int(dSlot)] < catalogs.displayNames[Int(multiModels[i].displaySlot)] {
                        multiModels[i].displaySlot = dSlot
                    }
                    return
                }
            }
            var costSum = FastDecimalSum()
            if row.isPriced {
                if let rare {
                    costSum.addExact(rare.totalUSD)
                } else {
                    costSum.addPico(row.totalCostPico)
                }
            }
            multiModels.append(
                SlotModelTally(
                    modelSlot: mSlot,
                    displaySlot: dSlot,
                    cost: costSum,
                    tokens: row.totalTokens
                )
            )
        }

        func orderedModels(totalCost: Decimal, catalogs: SlotCatalogs) -> [FinalizedSlotModelTally] {
            if !hasMultipleModels {
                guard primaryModelSlot >= 0 else { return [] }
                return [
                    FinalizedSlotModelTally(
                        modelSlot: primaryModelSlot,
                        displaySlot: primaryDisplaySlot,
                        cost: totalCost,
                        costSum: totalCostUSD,
                        tokens: totalTokens
                    )
                ]
            }
            return multiModels
                .map { tally in
                    FinalizedSlotModelTally(
                        modelSlot: tally.modelSlot,
                        displaySlot: tally.displaySlot,
                        cost: tally.cost.toDecimal(),
                        costSum: tally.cost,
                        tokens: tally.tokens
                    )
                }
                .sorted { lhs, rhs in
                    if lhs.cost != rhs.cost { return lhs.cost > rhs.cost }
                    if lhs.tokens != rhs.tokens { return lhs.tokens > rhs.tokens }
                    return catalogs.models[Int(lhs.modelSlot)].canonicalFamilyID
                        < catalogs.models[Int(rhs.modelSlot)].canonicalFamilyID
                }
        }
    }

    internal struct SlotModelEffortTally {
        let modelSlot: Int32
        var displaySlot: Int32
        let effortSlot: UInt8
        var requestCount: Int
        var totalTokens: Int64
        var cost: FastDecimalSum
        var thinkingTokens: Int64
        var outputTokens: Int64
    }

    internal struct SessionTreeAccumulator {
        let sessionSlot: Int32
        var hasTimestamp: Bool = false
        var startedAtRef: Double = 0.0
        var lastActivityAtRef: Double = 0.0
        var rootRequestCount: Int = 0
        var subagentRequestCount: Int = 0
        var pricedRequestCount: Int = 0
        var unpricedRequestCount: Int = 0
        var totalTokens: Int64 = 0
        var totalPromptTokens: Int64 = 0
        var totalOutputTokens: Int64 = 0
        var totalThinkingTokens: Int64 = 0
        var freshInputTokens: Int64 = 0
        var cacheReadTokens: Int64 = 0
        var cacheWriteTokens: Int64 = 0
        var pricedFreshInputTokens: Int64 = 0
        var pricedCacheReadTokens: Int64 = 0
        var pricedCacheWriteTokens: Int64 = 0
        var pricedOutputTokens: Int64 = 0
        var pricedThinkingTokens: Int64 = 0
        var cacheEligibleReadTokens: Int64 = 0
        var cacheEligiblePromptTokens: Int64 = 0
        var rootCostUSD = FastDecimalSum()
        var subagentCostUSD = FastDecimalSum()
        var freshInputCostUSD = FastDecimalSum()
        var cacheReadCostUSD = FastDecimalSum()
        var cacheWriteCostUSD = FastDecimalSum()
        var outputCostUSD = FastDecimalSum()
        var cacheNetSavingsUSD = FastDecimalSum()
        var longContextRequestCount: Int = 0
        var maxPromptTokens: Int64 = 0
        var rootSurfaceVotes: ConversationTreeResolver.SurfaceVotes = (0, 0, 0, 0)
        var allSurfaceVotes: ConversationTreeResolver.SurfaceVotes = (0, 0, 0, 0)
        var primaryModelSlot: Int32 = -1
        var primaryDisplaySlot: Int32 = -1
        var hasMultipleModels: Bool = false
        var multiModels: [SlotModelTally] = []
        var primarySliceModelSlot: Int32 = -1
        var primarySliceDisplaySlot: Int32 = -1
        var primarySliceEffortSlot: UInt8 = 4
        var hasMultipleModelSlices: Bool = false
        var multiModelSlices: [SlotModelEffortTally] = []
        var subagentLocalIndices: [Int32] = []
        var stepRecordIndices: [Int32] = []

        mutating func appendRow(
            recordIndex: Int32,
            row: PreparedTurnRow,
            isSubagent: Bool,
            rare: RareTurnDecimals?,
            catalogs: SlotCatalogs
        ) {
            // Record model & (model, effort) usage BEFORE updating cumulative cost/tokens so lazy
            // promotion seeds the prior single slot with exact prior totals.
            recordModelUsage(row: row, rare: rare, catalogs: catalogs)
            recordModelEffortSlice(row: row, rare: rare, catalogs: catalogs)

            if isSubagent {
                subagentRequestCount += 1
                if row.isPriced {
                    if let rare {
                        subagentCostUSD.addExact(rare.totalUSD)
                    } else {
                        subagentCostUSD.addPico(row.totalCostPico)
                    }
                }
            } else {
                rootRequestCount += 1
                if row.isPriced {
                    if let rare {
                        rootCostUSD.addExact(rare.totalUSD)
                    } else {
                        rootCostUSD.addPico(row.totalCostPico)
                    }
                }
            }

            let rowCacheWrite = UsageTokenLimits.saturatingAdd(row.cacheWrite5mTokens, row.cacheWrite1hTokens)
            totalTokens = UsageTokenLimits.saturatingAdd(totalTokens, row.totalTokens)
            totalPromptTokens = UsageTokenLimits.saturatingAdd(totalPromptTokens, row.totalPromptTokens)
            totalOutputTokens = UsageTokenLimits.saturatingAdd(totalOutputTokens, row.outputTokens)
            totalThinkingTokens = UsageTokenLimits.saturatingAdd(totalThinkingTokens, row.thinkingTokens)
            freshInputTokens = UsageTokenLimits.saturatingAdd(freshInputTokens, row.inputTokens)
            cacheReadTokens = UsageTokenLimits.saturatingAdd(cacheReadTokens, row.cacheReadTokens)
            cacheWriteTokens = UsageTokenLimits.saturatingAdd(cacheWriteTokens, rowCacheWrite)
            if row.totalPromptTokens > maxPromptTokens {
                maxPromptTokens = row.totalPromptTokens
            }
            if row.isPriced {
                pricedRequestCount += 1
                pricedFreshInputTokens = UsageTokenLimits.saturatingAdd(pricedFreshInputTokens, row.inputTokens)
                pricedCacheReadTokens = UsageTokenLimits.saturatingAdd(pricedCacheReadTokens, row.cacheReadTokens)
                pricedCacheWriteTokens = UsageTokenLimits.saturatingAdd(pricedCacheWriteTokens, rowCacheWrite)
                pricedOutputTokens = UsageTokenLimits.saturatingAdd(pricedOutputTokens, row.outputTokens)
                pricedThinkingTokens = UsageTokenLimits.saturatingAdd(pricedThinkingTokens, row.thinkingTokens)
                if let rare {
                    freshInputCostUSD.addExact(rare.inputUSD)
                    cacheReadCostUSD.addExact(rare.cacheReadUSD)
                    cacheWriteCostUSD.addExact(rare.cacheWriteUSD)
                    outputCostUSD.addExact(rare.outputUSD)
                    cacheNetSavingsUSD.addExact(rare.cacheNetSavingsUSD)
                } else {
                    freshInputCostUSD.addPico(row.inputCostPico)
                    cacheReadCostUSD.addPico(row.cacheReadCostPico)
                    cacheWriteCostUSD.addPico(row.cacheWriteCostPico)
                    outputCostUSD.addPico(row.outputCostPico)
                    cacheNetSavingsUSD.addPico(row.cacheNetSavingsPico)
                }
            } else {
                unpricedRequestCount += 1
            }
            if row.usedAboveThreshold {
                longContextRequestCount += 1
            }
            if row.hasCacheHitRate {
                cacheEligibleReadTokens = UsageTokenLimits.saturatingAdd(cacheEligibleReadTokens, row.cacheReadTokens)
                cacheEligiblePromptTokens = UsageTokenLimits.saturatingAdd(cacheEligiblePromptTokens, row.totalPromptTokens)
            }
            if row.hasTimestamp {
                let tsRef = row.timestampRef
                if !hasTimestamp {
                    hasTimestamp = true
                    startedAtRef = tsRef
                    lastActivityAtRef = tsRef
                } else {
                    if tsRef < startedAtRef { startedAtRef = tsRef }
                    if tsRef > lastActivityAtRef { lastActivityAtRef = tsRef }
                }
            }
            switch row.surfaceCode {
            case 1:
                allSurfaceVotes.antigravity += 1
                if !isSubagent { rootSurfaceVotes.antigravity += 1 }
            case 2:
                allSurfaceVotes.cli += 1
                if !isSubagent { rootSurfaceVotes.cli += 1 }
            case 3:
                allSurfaceVotes.ide += 1
                if !isSubagent { rootSurfaceVotes.ide += 1 }
            case 4:
                allSurfaceVotes.acp += 1
                if !isSubagent { rootSurfaceVotes.acp += 1 }
            default:
                break
            }
            stepRecordIndices.append(recordIndex)
        }

        private mutating func recordModelUsage(
            row: PreparedTurnRow,
            rare: RareTurnDecimals?,
            catalogs: SlotCatalogs
        ) {
            let mSlot = row.modelSlot
            let dSlot = row.requestDisplaySlot
            if !hasMultipleModels {
                if primaryModelSlot < 0 {
                    primaryModelSlot = mSlot
                    primaryDisplaySlot = dSlot
                    return
                }
                if primaryModelSlot == mSlot {
                    if dSlot != primaryDisplaySlot
                        && catalogs.displayNames[Int(dSlot)] < catalogs.displayNames[Int(primaryDisplaySlot)] {
                        primaryDisplaySlot = dSlot
                    }
                    return
                }
                hasMultipleModels = true
                var priorCost = rootCostUSD
                priorCost.add(subagentCostUSD)
                multiModels.append(
                    SlotModelTally(
                        modelSlot: primaryModelSlot,
                        displaySlot: primaryDisplaySlot,
                        cost: priorCost,
                        tokens: totalTokens
                    )
                )
            }
            for i in multiModels.indices {
                if multiModels[i].modelSlot == mSlot {
                    if row.isPriced {
                        if let rare {
                            multiModels[i].cost.addExact(rare.totalUSD)
                        } else {
                            multiModels[i].cost.addPico(row.totalCostPico)
                        }
                    }
                    multiModels[i].tokens = UsageTokenLimits.saturatingAdd(multiModels[i].tokens, row.totalTokens)
                    if dSlot != multiModels[i].displaySlot
                        && catalogs.displayNames[Int(dSlot)] < catalogs.displayNames[Int(multiModels[i].displaySlot)] {
                        multiModels[i].displaySlot = dSlot
                    }
                    return
                }
            }
            var costSum = FastDecimalSum()
            if row.isPriced {
                if let rare {
                    costSum.addExact(rare.totalUSD)
                } else {
                    costSum.addPico(row.totalCostPico)
                }
            }
            multiModels.append(
                SlotModelTally(
                    modelSlot: mSlot,
                    displaySlot: dSlot,
                    cost: costSum,
                    tokens: row.totalTokens
                )
            )
        }

        private mutating func recordModelEffortSlice(
            row: PreparedTurnRow,
            rare: RareTurnDecimals?,
            catalogs: SlotCatalogs
        ) {
            let mSlot = row.modelSlot
            let dSlot = row.requestDisplaySlot
            let eSlot = row.effortSlot
            if !hasMultipleModelSlices {
                if primarySliceModelSlot < 0 {
                    primarySliceModelSlot = mSlot
                    primarySliceDisplaySlot = dSlot
                    primarySliceEffortSlot = eSlot
                    return
                }
                if primarySliceModelSlot == mSlot && primarySliceEffortSlot == eSlot {
                    if dSlot != primarySliceDisplaySlot
                        && catalogs.displayNames[Int(dSlot)] < catalogs.displayNames[Int(primarySliceDisplaySlot)] {
                        primarySliceDisplaySlot = dSlot
                    }
                    return
                }
                hasMultipleModelSlices = true
                var priorCost = rootCostUSD
                priorCost.add(subagentCostUSD)
                multiModelSlices.append(
                    SlotModelEffortTally(
                        modelSlot: primarySliceModelSlot,
                        displaySlot: primarySliceDisplaySlot,
                        effortSlot: primarySliceEffortSlot,
                        requestCount: rootRequestCount + subagentRequestCount,
                        totalTokens: totalTokens,
                        cost: priorCost,
                        thinkingTokens: totalThinkingTokens,
                        outputTokens: totalOutputTokens
                    )
                )
            }
            for i in multiModelSlices.indices {
                if multiModelSlices[i].modelSlot == mSlot && multiModelSlices[i].effortSlot == eSlot {
                    multiModelSlices[i].requestCount += 1
                    multiModelSlices[i].totalTokens = UsageTokenLimits.saturatingAdd(multiModelSlices[i].totalTokens, row.totalTokens)
                    multiModelSlices[i].thinkingTokens = UsageTokenLimits.saturatingAdd(multiModelSlices[i].thinkingTokens, row.thinkingTokens)
                    multiModelSlices[i].outputTokens = UsageTokenLimits.saturatingAdd(multiModelSlices[i].outputTokens, row.outputTokens)
                    if row.isPriced {
                        if let rare {
                            multiModelSlices[i].cost.addExact(rare.totalUSD)
                        } else {
                            multiModelSlices[i].cost.addPico(row.totalCostPico)
                        }
                    }
                    if dSlot != multiModelSlices[i].displaySlot
                        && catalogs.displayNames[Int(dSlot)] < catalogs.displayNames[Int(multiModelSlices[i].displaySlot)] {
                        multiModelSlices[i].displaySlot = dSlot
                    }
                    return
                }
            }
            var costSum = FastDecimalSum()
            if row.isPriced {
                if let rare {
                    costSum.addExact(rare.totalUSD)
                } else {
                    costSum.addPico(row.totalCostPico)
                }
            }
            multiModelSlices.append(
                SlotModelEffortTally(
                    modelSlot: mSlot,
                    displaySlot: dSlot,
                    effortSlot: eSlot,
                    requestCount: 1,
                    totalTokens: row.totalTokens,
                    cost: costSum,
                    thinkingTokens: row.thinkingTokens,
                    outputTokens: row.outputTokens
                )
            )
        }

        func orderedModelSlices(
            totalCost: Decimal,
            totalCostDouble: Double,
            catalogs: SlotCatalogs
        ) -> [UsageSessionModelSlice] {
            if !hasMultipleModelSlices {
                guard primarySliceModelSlot >= 0 else { return [] }
                return [
                    UsageSessionModelSlice(
                        canonicalModelID: catalogs.models[Int(primarySliceModelSlot)].canonicalFamilyID,
                        displayName: catalogs.displayNames[Int(primarySliceDisplaySlot)],
                        effortTier: UsageEffortTier.fromSlotIndex(primarySliceEffortSlot),
                        requestCount: rootRequestCount + subagentRequestCount,
                        totalTokens: totalTokens,
                        estimatedCostUSD: totalCost,
                        costShare: totalCostDouble > 0 ? 1.0 : 0.0,
                        thinkingTokens: totalThinkingTokens,
                        outputTokens: totalOutputTokens
                    )
                ]
            }
            return multiModelSlices
                .map { tally -> UsageSessionModelSlice in
                    let costDec = tally.cost.toDecimal()
                    let costDouble = UsageAggregator.decimalToDouble(costDec)
                    let share: Double = totalCostDouble > 0
                        ? min(max(costDouble / totalCostDouble, 0.0), 1.0)
                        : 0.0
                    return UsageSessionModelSlice(
                        canonicalModelID: catalogs.models[Int(tally.modelSlot)].canonicalFamilyID,
                        displayName: catalogs.displayNames[Int(tally.displaySlot)],
                        effortTier: UsageEffortTier.fromSlotIndex(tally.effortSlot),
                        requestCount: tally.requestCount,
                        totalTokens: tally.totalTokens,
                        estimatedCostUSD: costDec,
                        costShare: share,
                        thinkingTokens: tally.thinkingTokens,
                        outputTokens: tally.outputTokens
                    )
                }
                .sorted { lhs, rhs in
                    if lhs.estimatedCostUSD != rhs.estimatedCostUSD {
                        return lhs.estimatedCostUSD > rhs.estimatedCostUSD
                    }
                    if lhs.totalTokens != rhs.totalTokens {
                        return lhs.totalTokens > rhs.totalTokens
                    }
                    if lhs.canonicalModelID != rhs.canonicalModelID {
                        return lhs.canonicalModelID < rhs.canonicalModelID
                    }
                    return lhs.effortTier.slotIndex < rhs.effortTier.slotIndex
                }
        }

        func orderedModels(totalCost: Decimal, catalogs: SlotCatalogs) -> [FinalizedSlotModelTally] {
            if !hasMultipleModels {
                guard primaryModelSlot >= 0 else { return [] }
                var totalSum = rootCostUSD
                totalSum.add(subagentCostUSD)
                return [
                    FinalizedSlotModelTally(
                        modelSlot: primaryModelSlot,
                        displaySlot: primaryDisplaySlot,
                        cost: totalCost,
                        costSum: totalSum,
                        tokens: totalTokens
                    )
                ]
            }
            return multiModels
                .map { tally in
                    FinalizedSlotModelTally(
                        modelSlot: tally.modelSlot,
                        displaySlot: tally.displaySlot,
                        cost: tally.cost.toDecimal(),
                        costSum: tally.cost,
                        tokens: tally.tokens
                    )
                }
                .sorted { lhs, rhs in
                    if lhs.cost != rhs.cost { return lhs.cost > rhs.cost }
                    if lhs.tokens != rhs.tokens { return lhs.tokens > rhs.tokens }
                    return catalogs.models[Int(lhs.modelSlot)].canonicalFamilyID
                        < catalogs.models[Int(rhs.modelSlot)].canonicalFamilyID
                }
        }
    }

    internal struct WorkspaceAccumulator {
        let workspaceSlot: Int32
        var sessionCount: Int = 0
        var subagentCount: Int = 0
        var requestCount: Int = 0
        var longContextRequestCount: Int = 0
        var pricedRequestCount: Int = 0
        var unpricedRequestCount: Int = 0
        var totalTokens: Int64 = 0
        var totalCostUSD = FastDecimalSum()
        var cacheNetSavingsUSD = FastDecimalSum()
        var cacheEligibleReadTokens: Int64 = 0
        var cacheEligiblePromptTokens: Int64 = 0
        var primaryModelSlot: Int32 = -1
        var primaryDisplaySlot: Int32 = -1
        var primaryModelCost = FastDecimalSum()
        var primaryModelTokens: Int64 = 0
        var hasMultipleModels: Bool = false
        var multiModels: [SlotModelTally] = []

        mutating func appendSession(
            subagentCount: Int,
            requestCount: Int,
            longContextRequestCount: Int,
            pricedRequestCount: Int,
            unpricedRequestCount: Int,
            totalTokens: Int64,
            rootCost: FastDecimalSum,
            subagentCost: FastDecimalSum,
            cacheNetSavings: FastDecimalSum,
            cacheEligibleRead: Int64,
            cacheEligiblePrompt: Int64,
            orderedModels: [FinalizedSlotModelTally],
            catalogs: SlotCatalogs
        ) {
            self.sessionCount += 1
            self.subagentCount += subagentCount
            self.requestCount += requestCount
            self.longContextRequestCount += longContextRequestCount
            self.pricedRequestCount += pricedRequestCount
            self.unpricedRequestCount += unpricedRequestCount
            self.totalTokens = UsageTokenLimits.saturatingAdd(self.totalTokens, totalTokens)
            self.totalCostUSD.add(rootCost)
            self.totalCostUSD.add(subagentCost)
            self.cacheNetSavingsUSD.add(cacheNetSavings)
            self.cacheEligibleReadTokens = UsageTokenLimits.saturatingAdd(self.cacheEligibleReadTokens, cacheEligibleRead)
            self.cacheEligiblePromptTokens = UsageTokenLimits.saturatingAdd(self.cacheEligiblePromptTokens, cacheEligiblePrompt)

            for modelStat in orderedModels {
                recordModelUsage(
                    modelSlot: modelStat.modelSlot,
                    displaySlot: modelStat.displaySlot,
                    costSum: modelStat.costSum,
                    tokens: modelStat.tokens,
                    catalogs: catalogs
                )
            }
        }

        private mutating func recordModelUsage(
            modelSlot: Int32,
            displaySlot: Int32,
            costSum: FastDecimalSum,
            tokens: Int64,
            catalogs: SlotCatalogs
        ) {
            if !hasMultipleModels {
                if primaryModelSlot < 0 {
                    primaryModelSlot = modelSlot
                    primaryDisplaySlot = displaySlot
                    primaryModelCost = costSum
                    primaryModelTokens = tokens
                    return
                }
                if primaryModelSlot == modelSlot {
                    primaryModelCost.add(costSum)
                    primaryModelTokens = UsageTokenLimits.saturatingAdd(primaryModelTokens, tokens)
                    if displaySlot != primaryDisplaySlot
                        && catalogs.displayNames[Int(displaySlot)] < catalogs.displayNames[Int(primaryDisplaySlot)] {
                        primaryDisplaySlot = displaySlot
                    }
                    return
                }
                hasMultipleModels = true
                multiModels.append(
                    SlotModelTally(
                        modelSlot: primaryModelSlot,
                        displaySlot: primaryDisplaySlot,
                        cost: primaryModelCost,
                        tokens: primaryModelTokens
                    )
                )
            }
            for i in multiModels.indices {
                if multiModels[i].modelSlot == modelSlot {
                    multiModels[i].cost.add(costSum)
                    multiModels[i].tokens = UsageTokenLimits.saturatingAdd(multiModels[i].tokens, tokens)
                    if displaySlot != multiModels[i].displaySlot
                        && catalogs.displayNames[Int(displaySlot)] < catalogs.displayNames[Int(multiModels[i].displaySlot)] {
                        multiModels[i].displaySlot = displaySlot
                    }
                    return
                }
            }
            multiModels.append(
                SlotModelTally(
                    modelSlot: modelSlot,
                    displaySlot: displaySlot,
                    cost: costSum,
                    tokens: tokens
                )
            )
        }

        func topModelDisplayName(catalogs: SlotCatalogs) -> String? {
            if !hasMultipleModels {
                guard primaryDisplaySlot >= 0 else { return nil }
                return catalogs.displayNames[Int(primaryDisplaySlot)]
            }
            guard let best = multiModels.min(by: { lhs, rhs in
                let lc = lhs.cost.toDecimal()
                let rc = rhs.cost.toDecimal()
                if lc != rc { return lc > rc }
                if lhs.tokens != rhs.tokens { return lhs.tokens > rhs.tokens }
                return catalogs.models[Int(lhs.modelSlot)].canonicalFamilyID
                    < catalogs.models[Int(rhs.modelSlot)].canonicalFamilyID
            }) else {
                return nil
            }
            return catalogs.displayNames[Int(best.displaySlot)]
        }
    }

    // MARK: - Priority 2 Accumulators, Activity Heatmaps & Rolling 5h Burn Rate

    internal struct EffortAccumulator {
        var requestCount: Int = 0
        var pricedRequestCount: Int = 0
        var unpricedRequestCount: Int = 0
        var thinkingReportedRequestCount: Int = 0
        var totalTokens: Int64 = 0
        var inputTokens: Int64 = 0
        var outputTokens: Int64 = 0
        var thinkingTokens: Int64 = 0
        var cacheReadTokens: Int64 = 0
        var cacheWriteTokens: Int64 = 0
        var totalCostUSD = FastDecimalSum()
        var cacheNetSavingsUSD = FastDecimalSum()
        var longContextRequestCount: Int = 0

        @inline(__always)
        mutating func appendRow(
            _ row: PreparedTurnRow,
            turnCacheWrite: Int64,
            rare: RareTurnDecimals?
        ) {
            requestCount += 1
            if row.hasThinkingTokens {
                thinkingReportedRequestCount += 1
            }
            totalTokens = UsageTokenLimits.saturatingAdd(totalTokens, row.totalTokens)
            inputTokens = UsageTokenLimits.saturatingAdd(inputTokens, row.inputTokens)
            outputTokens = UsageTokenLimits.saturatingAdd(outputTokens, row.outputTokens)
            thinkingTokens = UsageTokenLimits.saturatingAdd(thinkingTokens, row.thinkingTokens)
            cacheReadTokens = UsageTokenLimits.saturatingAdd(cacheReadTokens, row.cacheReadTokens)
            cacheWriteTokens = UsageTokenLimits.saturatingAdd(cacheWriteTokens, turnCacheWrite)
            if row.usedAboveThreshold {
                longContextRequestCount += 1
            }
            if row.isPriced {
                pricedRequestCount += 1
                if let rare {
                    totalCostUSD.addExact(rare.totalUSD)
                    cacheNetSavingsUSD.addExact(rare.cacheNetSavingsUSD)
                } else {
                    totalCostUSD.addPico(row.totalCostPico)
                    cacheNetSavingsUSD.addPico(row.cacheNetSavingsPico)
                }
            } else {
                unpricedRequestCount += 1
            }
        }
    }

    internal typealias SurfaceAccumulator = EffortAccumulator

    internal struct MatrixCellAccumulator: Sendable {
        var requestCount: Int = 0
        var pricedRequestCount: Int = 0
        var unpricedRequestCount: Int = 0
        var totalTokens: Int64 = 0
        var totalCostUSD = FastDecimalSum()

        @inline(__always)
        mutating func appendRow(_ row: PreparedTurnRow, rare: RareTurnDecimals?) {
            requestCount += 1
            totalTokens = UsageTokenLimits.saturatingAdd(totalTokens, row.totalTokens)
            if row.isPriced {
                pricedRequestCount += 1
                if let rare {
                    totalCostUSD.addExact(rare.totalUSD)
                } else {
                    totalCostUSD.addPico(row.totalCostPico)
                }
            } else {
                unpricedRequestCount += 1
            }
        }
    }

    @inline(__always)
    internal static func surfaceSlotIndex(for surface: UsageClientSurface) -> UInt8 {
        switch surface {
        case .antigravity: return 0
        case .antigravityCLI: return 1
        case .antigravityIDE: return 2
        case .antigravityACP: return 3
        case .unknown: return 4
        }
    }

    @inline(__always)
    internal static func surfaceFromSlotIndex(_ slot: UInt8) -> UsageClientSurface {
        switch slot {
        case 0: return .antigravity
        case 1: return .antigravityCLI
        case 2: return .antigravityIDE
        case 3: return .antigravityACP
        default: return .unknown
        }
    }

    @inline(__always)
    internal static func floorDiv(_ a: Int64, _ b: Int64) -> Int64 {
        let q = a / b
        let r = a % b
        return r < 0 ? (q - 1) : q
    }

    @inline(__always)
    internal static func epochHourIndex(for date: Date) -> Int64 {
        let t = date.timeIntervalSince1970
        guard t.isFinite else { return 0 }
        let clamped = min(max(t, -62_135_596_800.0), 253_402_300_799.0)
        return floorDiv(Int64(floor(clamped)), 3_600)
    }

    /// Howard Hinnant proleptic Gregorian civil-date -> days since 1970-01-01 (pure Swift, zero ICU).
    @inline(__always)
    internal static func unixDaysFromCivilDate(year: Int, month: Int, day: Int) -> Int64 {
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

    /// Howard Hinnant days since 1970-01-01 -> proleptic Gregorian `(year, month, day)` (pure Swift, zero ICU).
    @inline(__always)
    internal static func civilDateFromUnixDays(_ z: Int64) -> (year: Int, month: Int, day: Int) {
        let zAdj = z + 719_468
        let era = (zAdj >= 0 ? zAdj : zAdj - 146_096) / 146_097
        let doe = zAdj - era * 146_097
        let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365
        let y = yoe + era * 400
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let d = doy - (153 * mp + 2) / 5 + 1
        let m = mp + (mp < 10 ? 3 : -9)
        let year = y + (m <= 2 ? 1 : 0)
        return (Int(year), Int(m), Int(d))
    }

    /// Monday = 0 ... Sunday = 6 (1970-01-01 was Thursday = 3).
    @inline(__always)
    internal static func weekdayMon0FromUnixDays(_ z: Int64) -> Int {
        Int(((z + 3) % 7 + 7) % 7)
    }

    @inline(__always)
    internal static func intensityBucket(tokens: Int64, maxTokens: Int64) -> Int {
        guard tokens > 0, maxTokens > 0 else { return 0 }
        let ratio = sqrt(Double(tokens) / Double(maxTokens))
        if ratio <= 0.25 { return 1 }
        if ratio <= 0.50 { return 2 }
        if ratio <= 0.75 { return 3 }
        return 4
    }

    @inline(__always)
    internal static func costIntensityBucket(costUSD: Decimal, maxCostUSD: Decimal, pricedCount: Int) -> Int {
        guard pricedCount > 0 else { return 0 }
        let costD = decimalToDouble(costUSD)
        let maxD = decimalToDouble(maxCostUSD)
        guard costD > 0, maxD > 0 else { return 0 }
        let ratio = sqrt(costD / maxD)
        if ratio <= 0.25 { return 1 }
        if ratio <= 0.50 { return 2 }
        if ratio <= 0.75 { return 3 }
        return 4
    }

    internal enum TrendPaddingWindow {
        case hourly(start: Date, endInclusive: Date)
        case daily(start: Date, endInclusive: Date)

        static func forTimeRange(_ timeRange: UsageTimeRange, cutoffDate: Date?, now: Date) -> TrendPaddingWindow? {
            guard let cutoffDate else { return nil }
            switch timeRange {
            case .day24h:
                return .hourly(start: cutoffDate, endInclusive: now)
            case .days7, .days30:
                return .daily(start: cutoffDate, endInclusive: now)
            case .all:
                return nil
            }
        }

        static func forPreset(_ preset: UsageRangePreset, cutoffDate: Date?, now: Date, calendar: Calendar) -> TrendPaddingWindow? {
            guard let cutoffDate else { return nil }
            switch preset {
            case .today:
                return .hourly(start: calendar.startOfDay(for: now), endInclusive: now)
            case .last24h:
                return .hourly(start: cutoffDate, endInclusive: now)
            case .days7, .days14, .days30:
                return .daily(start: cutoffDate, endInclusive: now)
            case .all:
                return nil
            }
        }

        static func forCustomRange(_ range: UsageCustomDateRange, now _: Date, calendar: Calendar) -> TrendPaddingWindow? {
            guard let interval = range.dateInterval(calendar: calendar) else { return nil }
            let lastInstant = interval.end.addingTimeInterval(-1)
            if range.usesHourlyTrend {
                return .hourly(start: interval.start, endInclusive: lastInstant)
            } else {
                return .daily(start: interval.start, endInclusive: lastInstant)
            }
        }
    }

    internal struct WindowBoundsInfo {
        let startCivil: Int64?
        let endCivilInclusive: Int64?
        let startHourTotal: Int64?
        let endHourTotalInclusive: Int64?
        let restrictHours: Bool

        static func from(cutoffDate: Date?, now: Date, calendar: Calendar) -> WindowBoundsInfo {
            guard let cutoffDate else {
                return WindowBoundsInfo(
                    startCivil: nil,
                    endCivilInclusive: nil,
                    startHourTotal: nil,
                    endHourTotalInclusive: nil,
                    restrictHours: false
                )
            }
            return fromInterval(start: cutoffDate, endInclusive: now, calendar: calendar)
        }

        static func from(interval: DateInterval?, calendar: Calendar) -> WindowBoundsInfo {
            guard let interval, interval.end > interval.start else {
                return WindowBoundsInfo(
                    startCivil: 1,
                    endCivilInclusive: 0,
                    startHourTotal: 1,
                    endHourTotalInclusive: 0,
                    restrictHours: true
                )
            }
            return fromInterval(start: interval.start, endInclusive: interval.end.addingTimeInterval(-1), calendar: calendar)
        }

        private static func fromInterval(start: Date, endInclusive: Date, calendar: Calendar) -> WindowBoundsInfo {
            guard start <= endInclusive else {
                return WindowBoundsInfo(
                    startCivil: 1,
                    endCivilInclusive: 0,
                    startHourTotal: 1,
                    endHourTotalInclusive: 0,
                    restrictHours: true
                )
            }
            let sComps = calendar.dateComponents([.year, .month, .day, .hour], from: start)
            let eComps = calendar.dateComponents([.year, .month, .day, .hour], from: endInclusive)
            let sCivil = unixDaysFromCivilDate(year: sComps.year ?? 1970, month: sComps.month ?? 1, day: sComps.day ?? 1)
            let eCivil = unixDaysFromCivilDate(year: eComps.year ?? 1970, month: eComps.month ?? 1, day: eComps.day ?? 1)
            let sTotalH = sCivil * 24 + Int64(min(max(sComps.hour ?? 0, 0), 23))
            let eTotalH = eCivil * 24 + Int64(min(max(eComps.hour ?? 0, 0), 23))
            let restrictHours = endInclusive.timeIntervalSince(start) < 7.0 * 86_400.0
            return WindowBoundsInfo(
                startCivil: sCivil,
                endCivilInclusive: eCivil,
                startHourTotal: sTotalH,
                endHourTotalInclusive: eTotalH,
                restrictHours: restrictHours
            )
        }
    }

    @inline(__always)
    private static func localMidnightDate(
        forCivilDay civilDay: Int64,
        timeZone: TimeZone,
        fixedOffsetSeconds: Double?
    ) -> Date {
        let utcMidnightSeconds = Double(civilDay) * 86_400.0
        if let fixedOffsetSeconds {
            return Date(timeIntervalSince1970: utcMidnightSeconds - fixedOffsetSeconds)
        }
        let utcMidnight = Date(timeIntervalSince1970: utcMidnightSeconds)
        let offset1 = timeZone.secondsFromGMT(for: utcMidnight)
        let candidate = Date(timeIntervalSince1970: utcMidnightSeconds - Double(offset1))
        let offset2 = timeZone.secondsFromGMT(for: candidate)
        if offset2 == offset1 {
            return candidate
        }
        return Date(timeIntervalSince1970: utcMidnightSeconds - Double(offset2))
    }

    @inline(__always)
    private static func fixedOffsetIfKnownUTC(_ tz: TimeZone, referenceNow: Date, approxAfter: Date) -> Double? {
        let id = tz.identifier
        if id == "UTC" || id == "GMT" || id == "Etc/UTC" || id == "Etc/GMT" {
            return 0.0
        }
        return tz.nextDaylightSavingTimeTransition(after: approxAfter) == nil
            ? Double(tz.secondsFromGMT(for: referenceNow))
            : nil
    }

    internal static func buildActivityMatrix(
        matrixCells: [MatrixCellAccumulator],
        timestampedTurnCount: Int,
        cutoffDate: Date?,
        now: Date,
        calendar: Calendar
    ) -> UsageActivityMatrixSnapshot {
        var maxCellTokens: Int64 = 0
        var maxCellCostUSD: Decimal = .zero
        var activeCellCount = 0
        var peakIndex = -1
        var peakCostDec: Decimal = .zero
        var peakRequests = 0

        for idx in 0..<168 {
            let acc = matrixCells[idx]
            guard acc.requestCount > 0 else { continue }
            activeCellCount += 1
            let cDec = acc.pricedRequestCount > 0 ? acc.totalCostUSD.toDecimal() : .zero
            if acc.pricedRequestCount > 0 && cDec > maxCellCostUSD {
                maxCellCostUSD = cDec
            }
            if acc.totalTokens > maxCellTokens {
                maxCellTokens = acc.totalTokens
                peakIndex = idx
                peakCostDec = cDec
                peakRequests = acc.requestCount
            } else if acc.totalTokens == maxCellTokens && peakIndex >= 0 {
                if cDec > peakCostDec || (cDec == peakCostDec && acc.requestCount > peakRequests) {
                    peakIndex = idx
                    peakCostDec = cDec
                    peakRequests = acc.requestCount
                }
            }
        }

        // Determine inside-window mask when the selected window spans fewer than 7 full days (e.g., 24H / Today).
        var restrictWindow = false
        var insideMask0: UInt64 = 0
        var insideMask1: UInt64 = 0
        var insideMask2: UInt64 = 0
        if let cutoffDate, now.timeIntervalSince(cutoffDate) < 7.0 * 86_400.0 {
            restrictWindow = true
            if cutoffDate <= now {
                let startComps = calendar.dateComponents([.year, .month, .day, .hour], from: cutoffDate)
                let endComps = calendar.dateComponents([.year, .month, .day, .hour], from: now)
                let startCivil = unixDaysFromCivilDate(
                    year: startComps.year ?? 1970,
                    month: startComps.month ?? 1,
                    day: startComps.day ?? 1
                )
                let endCivil = unixDaysFromCivilDate(
                    year: endComps.year ?? 1970,
                    month: endComps.month ?? 1,
                    day: endComps.day ?? 1
                )
                let startTotalHour = startCivil * 24 + Int64(min(max(startComps.hour ?? 0, 0), 23))
                let endTotalHour = endCivil * 24 + Int64(min(max(endComps.hour ?? 0, 0), 23))
                if startTotalHour <= endTotalHour {
                    let cappedEnd = min(endTotalHour, startTotalHour + 167)
                    var h = startTotalHour
                    while h <= cappedEnd {
                        let dayCivil = floorDiv(h, 24)
                        let wd = weekdayMon0FromUnixDays(dayCivil)
                        let hr = Int(h - dayCivil * 24)
                        let bitIdx = wd * 24 + hr
                        if bitIdx < 64 {
                            insideMask0 |= (UInt64(1) &<< bitIdx)
                        } else if bitIdx < 128 {
                            insideMask1 |= (UInt64(1) &<< (bitIdx - 64))
                        } else {
                            insideMask2 |= (UInt64(1) &<< (bitIdx - 128))
                        }
                        h += 1
                    }
                }
            }
        }

        var cells: [UsageWeekdayHourCell] = []
        cells.reserveCapacity(168)
        for weekday in 0..<7 {
            for hour in 0..<24 {
                let idx = weekday * 24 + hour
                let acc = matrixCells[idx]
                let state: UsageHeatmapCellState
                let costDec: Decimal
                let costBucket: Int
                let isBitSet: Bool
                if idx < 64 {
                    isBitSet = (insideMask0 & (UInt64(1) &<< idx)) != 0
                } else if idx < 128 {
                    isBitSet = (insideMask1 & (UInt64(1) &<< (idx - 64))) != 0
                } else {
                    isBitSet = (insideMask2 & (UInt64(1) &<< (idx - 128))) != 0
                }
                let inWindow = restrictWindow ? isBitSet : true
                if acc.requestCount > 0 {
                    let bucket = max(1, intensityBucket(tokens: acc.totalTokens, maxTokens: maxCellTokens))
                    state = .active(intensityBucket: bucket)
                    costDec = acc.pricedRequestCount > 0 ? acc.totalCostUSD.toDecimal() : .zero
                    costBucket = costIntensityBucket(costUSD: costDec, maxCostUSD: maxCellCostUSD, pricedCount: acc.pricedRequestCount)
                } else if restrictWindow && !isBitSet {
                    state = .outsideWindow
                    costDec = .zero
                    costBucket = 0
                } else {
                    state = .empty
                    costDec = .zero
                    costBucket = 0
                }
                cells.append(
                    UsageWeekdayHourCell(
                        weekdayIndex: weekday,
                        hour: hour,
                        requestCount: acc.requestCount,
                        totalTokens: acc.totalTokens,
                        estimatedCostUSD: costDec,
                        state: state,
                        pricedRequestCount: acc.pricedRequestCount,
                        unpricedRequestCount: acc.unpricedRequestCount,
                        costIntensityBucket: costBucket,
                        inSelectedWindow: inWindow
                    )
                )
            }
        }

        let peakCellID: String? = peakIndex >= 0
            ? "w\(peakIndex / 24)-h\(peakIndex % 24)"
            : nil

        return UsageActivityMatrixSnapshot(
            cells: cells,
            peakCellID: peakCellID,
            maxCellTokens: maxCellTokens,
            activeCellCount: activeCellCount,
            timestampedTurnCount: timestampedTurnCount
        )
    }

    internal static func buildEmptyCalendarHeatmap(
        referenceNow: Date,
        calendar: Calendar = .current
    ) -> UsageCalendarHeatmapSnapshot {
        buildCalendarHeatmap(
            days: [],
            dayCatalog: [],
            cutoffDate: nil,
            referenceNow: referenceNow,
            calendar: calendar
        )
    }

    internal static func buildCalendarHeatmap(
        days: [DailyAccumulator],
        dayCatalog: [DaySlotInfo],
        cutoffDate: Date?,
        referenceNow: Date,
        calendar: Calendar,
        previousHeatmap: UsageCalendarHeatmapSnapshot? = nil
    ) -> UsageCalendarHeatmapSnapshot {
        let nowComps = calendar.dateComponents([.year, .month, .day], from: referenceNow)
        let todayYear = nowComps.year ?? 1970
        let todayMonth = nowComps.month ?? 1
        let todayDay = nowComps.day ?? 1
        let todayCivil = unixDaysFromCivilDate(
            year: todayYear,
            month: todayMonth,
            day: todayDay
        )
        let todayDayID = formatISODate(year: todayYear, month: todayMonth, day: todayDay)
        let todayWeekdayMon0 = weekdayMon0FromUnixDays(todayCivil)
        let currentWeekMondayCivil = todayCivil - Int64(todayWeekdayMon0)
        // 24 full Mon...Sun weeks ending on the Sunday of `referenceNow`'s week (168 cells total).
        let totalCells = UsageCalendarHeatmapSnapshot.cellCount // 168
        let windowStartCivil = currentWeekMondayCivil - Int64((UsageCalendarHeatmapSnapshot.weekCount - 1) * 7)
        let todayOffset = Int(todayCivil - windowStartCivil) // always 161...167

        let cutoffCivil: Int64? = cutoffDate.map { date in
            let comps = calendar.dateComponents([.year, .month, .day], from: date)
            return unixDaysFromCivilDate(
                year: comps.year ?? 1970,
                month: comps.month ?? 1,
                day: comps.day ?? 1
            )
        }

        var dayLocalByOffset = [Int32](repeating: -1, count: totalCells)
        var maxDayTokens: Int64 = 0
        var maxDayCostUSD: Decimal = .zero
        var peakOffset = -1
        var peakCostDec: Decimal = .zero
        var peakRequests = 0

        for localIdx in days.indices {
            let acc = days[localIdx]
            let info = dayCatalog[Int(acc.daySlot)]
            let offset = info.civilDayNumber - windowStartCivil
            guard offset >= 0 && offset < Int64(totalCells) else { continue }
            let intOffset = Int(offset)
            dayLocalByOffset[intOffset] = Int32(localIdx)
            if acc.requestCount > 0 {
                let cDec = acc.pricedRequestCount > 0 ? acc.totalCostUSD.toDecimal() : .zero
                if acc.pricedRequestCount > 0 && cDec > maxDayCostUSD {
                    maxDayCostUSD = cDec
                }
                if acc.totalTokens > maxDayTokens {
                    maxDayTokens = acc.totalTokens
                    peakOffset = intOffset
                    peakCostDec = cDec
                    peakRequests = acc.requestCount
                } else if acc.totalTokens == maxDayTokens && peakOffset >= 0 {
                    if cDec > peakCostDec
                        || (cDec == peakCostDec && acc.requestCount > peakRequests)
                        || (cDec == peakCostDec && acc.requestCount == peakRequests && intOffset < peakOffset) {
                        peakOffset = intOffset
                        peakCostDec = cDec
                        peakRequests = acc.requestCount
                    }
                }
            }
        }

        let tz = calendar.timeZone
        let windowStartApprox = Date(timeIntervalSince1970: Double(windowStartCivil) * 86_400.0)
        let fixedOffsetSeconds = fixedOffsetIfKnownUTC(tz, referenceNow: referenceNow, approxAfter: windowStartApprox)
        let expectedWindowStart = localMidnightDate(
            forCivilDay: windowStartCivil,
            timeZone: tz,
            fixedOffsetSeconds: fixedOffsetSeconds
        )
        let reusePreviousCells = (previousHeatmap?.referenceDayID == todayDayID)
            && (previousHeatmap?.cells.count == totalCells)
            && (previousHeatmap?.cells.first?.dayStart == expectedWindowStart)

        var cells: [UsageCalendarDayCell]
        if reusePreviousCells, let prevCells = previousHeatmap?.cells {
            cells = prevCells
        } else {
            cells = []
            cells.reserveCapacity(totalCells)
        }
        var activeDayCount = 0
        var peakDayID: String? = nil

        for offset in 0..<totalCells {
            let cellCivil = windowStartCivil + Int64(offset)
            let weekIndex = offset / 7
            let weekdayIndex = offset % 7
            let localIdx = Int(dayLocalByOffset[offset])
            let isOutside = (cellCivil > todayCivil) || (cutoffCivil != nil && cellCivil < cutoffCivil!)

            if localIdx >= 0 {
                let acc = days[localIdx]
                let info = dayCatalog[Int(acc.daySlot)]
                let state: UsageHeatmapCellState
                let costDec: Decimal
                let costBucket: Int
                if acc.requestCount > 0 {
                    activeDayCount += 1
                    let bucket = max(1, intensityBucket(tokens: acc.totalTokens, maxTokens: maxDayTokens))
                    state = .active(intensityBucket: bucket)
                    costDec = acc.pricedRequestCount > 0 ? acc.totalCostUSD.toDecimal() : .zero
                    costBucket = costIntensityBucket(costUSD: costDec, maxCostUSD: maxDayCostUSD, pricedCount: acc.pricedRequestCount)
                    if offset == peakOffset {
                        peakDayID = info.dayKey
                    }
                } else {
                    state = isOutside ? .outsideWindow : .empty
                    costDec = .zero
                    costBucket = 0
                }
                let updatedCell = UsageCalendarDayCell(
                    id: info.dayKey,
                    dayStart: info.dayStart,
                    weekIndex: weekIndex,
                    weekdayIndex: weekdayIndex,
                    requestCount: acc.requestCount,
                    totalTokens: acc.totalTokens,
                    estimatedCostUSD: costDec,
                    state: state,
                    pricedRequestCount: acc.pricedRequestCount,
                    unpricedRequestCount: acc.unpricedRequestCount,
                    costIntensityBucket: costBucket,
                    inSelectedWindow: !isOutside
                )
                if reusePreviousCells {
                    cells[offset] = updatedCell
                } else {
                    cells.append(updatedCell)
                }
            } else {
                let targetState: UsageHeatmapCellState = isOutside ? .outsideWindow : .empty
                let targetInWindow = !isOutside
                if reusePreviousCells {
                    let existing = cells[offset]
                    if existing.requestCount == 0 {
                        if existing.state != targetState
                            || existing.inSelectedWindow != targetInWindow
                            || existing.totalTokens != 0
                            || existing.pricedRequestCount != 0
                            || existing.unpricedRequestCount != 0
                            || existing.costIntensityBucket != 0
                            || existing.estimatedCostUSD != .zero {
                            cells[offset] = UsageCalendarDayCell(
                                id: existing.id,
                                dayStart: existing.dayStart,
                                weekIndex: weekIndex,
                                weekdayIndex: weekdayIndex,
                                requestCount: 0,
                                totalTokens: 0,
                                estimatedCostUSD: .zero,
                                state: targetState,
                                pricedRequestCount: 0,
                                unpricedRequestCount: 0,
                                costIntensityBucket: 0,
                                inSelectedWindow: targetInWindow
                            )
                        }
                    } else {
                        let (y, m, d) = civilDateFromUnixDays(cellCivil)
                        let id = formatISODate(year: y, month: m, day: d)
                        let dayStart = localMidnightDate(
                            forCivilDay: cellCivil,
                            timeZone: tz,
                            fixedOffsetSeconds: fixedOffsetSeconds
                        )
                        cells[offset] = UsageCalendarDayCell(
                            id: id,
                            dayStart: dayStart,
                            weekIndex: weekIndex,
                            weekdayIndex: weekdayIndex,
                            requestCount: 0,
                            totalTokens: 0,
                            estimatedCostUSD: .zero,
                            state: targetState,
                            pricedRequestCount: 0,
                            unpricedRequestCount: 0,
                            costIntensityBucket: 0,
                            inSelectedWindow: targetInWindow
                        )
                    }
                } else {
                    let (y, m, d) = civilDateFromUnixDays(cellCivil)
                    let id = formatISODate(year: y, month: m, day: d)
                    let dayStart = localMidnightDate(
                        forCivilDay: cellCivil,
                        timeZone: tz,
                        fixedOffsetSeconds: fixedOffsetSeconds
                    )
                    cells.append(
                        UsageCalendarDayCell(
                            id: id,
                            dayStart: dayStart,
                            weekIndex: weekIndex,
                            weekdayIndex: weekdayIndex,
                            requestCount: 0,
                            totalTokens: 0,
                            estimatedCostUSD: .zero,
                            state: targetState,
                            pricedRequestCount: 0,
                            unpricedRequestCount: 0,
                            costIntensityBucket: 0,
                            inSelectedWindow: targetInWindow
                        )
                    )
                }
            }
        }

        // Compute streaks over days <= todayCivil (ignoring future slots > todayOffset).
        let clampedTodayOffset = min(max(todayOffset, 0), totalCells - 1)
        var longestStreak = 0
        var run = 0
        for i in 0...clampedTodayOffset {
            if cells[i].requestCount > 0 {
                run += 1
                if run > longestStreak { longestStreak = run }
            } else {
                run = 0
            }
        }

        var currentStreak = 0
        let streakAnchor: Int?
        if cells[clampedTodayOffset].requestCount > 0 {
            streakAnchor = clampedTodayOffset
        } else if clampedTodayOffset > 0 && cells[clampedTodayOffset - 1].requestCount > 0 {
            streakAnchor = clampedTodayOffset - 1
        } else {
            streakAnchor = nil
        }
        if var cursor = streakAnchor {
            while cursor >= 0 && cells[cursor].requestCount > 0 {
                currentStreak += 1
                cursor -= 1
            }
        }

        return UsageCalendarHeatmapSnapshot(
            cells: cells,
            activeDayCount: activeDayCount,
            currentStreakDays: currentStreak,
            longestStreakDays: longestStreak,
            peakDayID: peakDayID,
            maxDayTokens: maxDayTokens,
            windowStartDate: cells[0].dayStart,
            referenceDayID: todayDayID
        )
    }

    internal static func buildEmptyHistoricalRhythm(
        referenceNow: Date,
        calendar: Calendar = .current
    ) -> UsageHistoricalRhythmSnapshot {
        buildHistoricalRhythm(
            matrixCells: [MatrixCellAccumulator](repeating: MatrixCellAccumulator(), count: 168),
            days: [],
            timestampedTurnCount: 0,
            windowBounds: WindowBoundsInfo.from(cutoffDate: nil, now: referenceNow, calendar: calendar),
            referenceNow: referenceNow,
            calendar: calendar
        )
    }

    internal static func buildBaseWeekdayHourPairs(
        matrixCells: [MatrixCellAccumulator]
    ) -> BaseWeekdayHourPairs {
        var pairReqs = [Int](repeating: 0, count: 84)
        var pairPriced = [Int](repeating: 0, count: 84)
        var pairUnpriced = [Int](repeating: 0, count: 84)
        var pairTokens = [Int64](repeating: 0, count: 84)
        var pairCosts = [Decimal](repeating: .zero, count: 84)
        var maxPairTokens: Int64 = 0
        var maxPairCostUSD: Decimal = .zero
        var peakPairIdx = -1
        var peakPairCost: Decimal = .zero
        var peakPairReqs = 0

        for weekday in 0..<7 {
            for pairIdx in 0..<12 {
                let h0 = weekday * 24 + pairIdx * 2
                let h1 = h0 + 1
                let a0 = matrixCells[h0]
                let a1 = matrixCells[h1]
                let req = a0.requestCount + a1.requestCount
                let priced = a0.pricedRequestCount + a1.pricedRequestCount
                let unpriced = a0.unpricedRequestCount + a1.unpricedRequestCount
                let tokens = UsageTokenLimits.saturatingAdd(a0.totalTokens, a1.totalTokens)
                var costSum = a0.totalCostUSD
                costSum.add(a1.totalCostUSD)
                let costDec = priced > 0 ? costSum.toDecimal() : .zero

                let outIdx = weekday * 12 + pairIdx
                pairReqs[outIdx] = req
                pairPriced[outIdx] = priced
                pairUnpriced[outIdx] = unpriced
                pairTokens[outIdx] = tokens
                pairCosts[outIdx] = costDec

                if req > 0 {
                    if priced > 0 && costDec > maxPairCostUSD {
                        maxPairCostUSD = costDec
                    }
                    if tokens > maxPairTokens {
                        maxPairTokens = tokens
                        peakPairIdx = outIdx
                        peakPairCost = costDec
                        peakPairReqs = req
                    } else if tokens == maxPairTokens && peakPairIdx >= 0 {
                        if costDec > peakPairCost || (costDec == peakPairCost && req > peakPairReqs) {
                            peakPairIdx = outIdx
                            peakPairCost = costDec
                            peakPairReqs = req
                        }
                    }
                }
            }
        }

        var pairCells: [UsageWeekdayHourPairCell] = []
        pairCells.reserveCapacity(84)
        for weekday in 0..<7 {
            for pairIdx in 0..<12 {
                let idx = weekday * 12 + pairIdx
                let req = pairReqs[idx]
                let priced = pairPriced[idx]
                let unpriced = pairUnpriced[idx]
                let tokens = pairTokens[idx]
                let costDec = pairCosts[idx]
                let state: UsageHeatmapCellState
                let costBucket: Int
                if req > 0 {
                    let bucket = max(1, intensityBucket(tokens: tokens, maxTokens: maxPairTokens))
                    state = .active(intensityBucket: bucket)
                    costBucket = costIntensityBucket(costUSD: costDec, maxCostUSD: maxPairCostUSD, pricedCount: priced)
                } else {
                    state = .empty
                    costBucket = 0
                }
                pairCells.append(
                    UsageWeekdayHourPairCell(
                        weekdayIndex: weekday,
                        hourPairStart: pairIdx * 2,
                        requestCount: req,
                        pricedRequestCount: priced,
                        unpricedRequestCount: unpriced,
                        totalTokens: tokens,
                        estimatedCostUSD: costDec,
                        state: state,
                        costIntensityBucket: costBucket,
                        inSelectedWindow: true
                    )
                )
            }
        }
        let peakPairID: String? = peakPairIdx >= 0
            ? pairCells[peakPairIdx].id
            : nil
        return BaseWeekdayHourPairs(
            cells: pairCells,
            peakPairID: peakPairID,
            maxPairTokens: maxPairTokens,
            maxPairCostUSD: maxPairCostUSD
        )
    }

    internal static func resliceHistoricalRhythm(
        reusing previous: UsageHistoricalRhythmSnapshot,
        catalogs: SlotCatalogs,
        cutoffDate: Date?,
        now: Date
    ) -> UsageHistoricalRhythmSnapshot {
        let nowComps = catalogs.calendar.dateComponents([.year, .month, .day], from: now)
        let todayYear = nowComps.year ?? 1970
        let todayMonth = nowComps.month ?? 1
        let todayDay = nowComps.day ?? 1
        let todayCivil = unixDaysFromCivilDate(year: todayYear, month: todayMonth, day: todayDay)
        let todayDayID = formatISODate(year: todayYear, month: todayMonth, day: todayDay)
        let windowBounds = WindowBoundsInfo.from(cutoffDate: cutoffDate, now: now, calendar: catalogs.calendar)
        let todayWeekdayMon0 = weekdayMon0FromUnixDays(todayCivil)
        let currentWeekMondayCivil = todayCivil - Int64(todayWeekdayMon0)
        let calStartCivil = currentWeekMondayCivil - Int64((UsageHistoricalRhythmSnapshot.calendarWeekCount - 1) * 7)
        let tz = catalogs.calendar.timeZone
        let calStartApprox = Date(timeIntervalSince1970: Double(calStartCivil) * 86_400.0)
        let fixedOffsetSeconds = fixedOffsetIfKnownUTC(tz, referenceNow: now, approxAfter: calStartApprox)
        let expectedCalStart = localMidnightDate(
            forCivilDay: calStartCivil,
            timeZone: tz,
            fixedOffsetSeconds: fixedOffsetSeconds
        )

        if previous.referenceDayID == todayDayID,
           previous.timestampedTurnCount == catalogs.allHistoryTimestampedTurnCount,
           previous.weekdayHourPairs.count == UsageHistoricalRhythmSnapshot.pairMatrixCellCount,
           previous.calendar12Weeks.count == UsageHistoricalRhythmSnapshot.calendarCellCount,
           previous.calendar12Weeks.first?.dayStart == expectedCalStart {
            let pairCells: [UsageWeekdayHourPairCell]
            if windowBounds.restrictHours {
                var maskLow: UInt64 = 0
                var maskHigh: UInt32 = 0
                if let sH = windowBounds.startHourTotal,
                   let eH = windowBounds.endHourTotalInclusive,
                   sH <= eH {
                    let cappedEnd = min(eH, sH + 167)
                    var h = sH
                    while h <= cappedEnd {
                        let dayCivil = floorDiv(h, 24)
                        let wd = weekdayMon0FromUnixDays(dayCivil)
                        let hr = Int(h - dayCivil * 24)
                        let bitIdx = wd * 12 + (hr / 2)
                        if bitIdx < 64 {
                            maskLow |= (UInt64(1) &<< bitIdx)
                        } else {
                            maskHigh |= (UInt32(1) &<< (bitIdx - 64))
                        }
                        h += 1
                    }
                }
                var updated = previous.weekdayHourPairs
                for idx in 0..<84 {
                    let flag: Bool = idx < 64
                        ? (maskLow & (UInt64(1) &<< idx)) != 0
                        : (maskHigh & (UInt32(1) &<< (idx - 64))) != 0
                    if updated[idx].inSelectedWindow != flag {
                        updated[idx] = updated[idx].withInSelectedWindow(flag)
                    }
                }
                pairCells = updated
            } else {
                pairCells = catalogs.baseWeekdayHourPairs.cells
            }

            var calendarCells = previous.calendar12Weeks
            for offset in 0..<UsageHistoricalRhythmSnapshot.calendarCellCount {
                let cellCivil = calStartCivil + Int64(offset)
                let inWindow: Bool = {
                    if cellCivil > todayCivil { return false }
                    if let s = windowBounds.startCivil, cellCivil < s { return false }
                    if let e = windowBounds.endCivilInclusive, cellCivil > e { return false }
                    return true
                }()
                if calendarCells[offset].inSelectedWindow != inWindow {
                    calendarCells[offset] = calendarCells[offset].withInSelectedWindow(inWindow)
                }
            }

            return UsageHistoricalRhythmSnapshot(
                weekdayHourPairs: pairCells,
                calendar12Weeks: calendarCells,
                activeDayCount12Weeks: previous.activeDayCount12Weeks,
                currentStreakDays: previous.currentStreakDays,
                longestStreakDays: previous.longestStreakDays,
                peakDayID12Weeks: previous.peakDayID12Weeks,
                maxDayTokens12Weeks: previous.maxDayTokens12Weeks,
                maxDayCostUSD12Weeks: previous.maxDayCostUSD12Weeks,
                peakPairID: previous.peakPairID,
                maxPairTokens: previous.maxPairTokens,
                maxPairCostUSD: previous.maxPairCostUSD,
                timestampedTurnCount: previous.timestampedTurnCount,
                referenceDayID: previous.referenceDayID
            )
        }

        return buildHistoricalRhythm(
            matrixCells: catalogs.allHistoryMatrixCells,
            days: catalogs.allHistoryDays,
            timestampedTurnCount: catalogs.allHistoryTimestampedTurnCount,
            windowBounds: windowBounds,
            basePairs: catalogs.baseWeekdayHourPairs,
            referenceNow: now,
            calendar: catalogs.calendar
        )
    }

    internal static func buildHistoricalRhythm(
        matrixCells: [MatrixCellAccumulator],
        days: [HistoricalDayRecord],
        timestampedTurnCount: Int,
        windowBounds: WindowBoundsInfo,
        basePairs: BaseWeekdayHourPairs? = nil,
        referenceNow: Date,
        calendar: Calendar
    ) -> UsageHistoricalRhythmSnapshot {
        // 1. 7×12 2-hour weekday matrix over full history
        let resolvedBase = basePairs ?? buildBaseWeekdayHourPairs(matrixCells: matrixCells)
        let pairCells: [UsageWeekdayHourPairCell]
        if windowBounds.restrictHours {
            var pairMask = [Bool](repeating: false, count: 84)
            if let sH = windowBounds.startHourTotal,
               let eH = windowBounds.endHourTotalInclusive,
               sH <= eH {
                let cappedEnd = min(eH, sH + 167)
                var h = sH
                while h <= cappedEnd {
                    let dayCivil = floorDiv(h, 24)
                    let wd = weekdayMon0FromUnixDays(dayCivil)
                    let hr = Int(h - dayCivil * 24)
                    pairMask[wd * 12 + (hr / 2)] = true
                    h += 1
                }
            }
            var updated = resolvedBase.cells
            for idx in 0..<84 where !pairMask[idx] {
                updated[idx] = updated[idx].withInSelectedWindow(false)
            }
            pairCells = updated
        } else {
            pairCells = resolvedBase.cells
        }
        let maxPairTokens = resolvedBase.maxPairTokens
        let maxPairCostUSD = resolvedBase.maxPairCostUSD
        let peakPairID = resolvedBase.peakPairID

        // 2. 12-week (84-day) Monday-to-Sunday calendar heatmap over full history
        let nowComps = calendar.dateComponents([.year, .month, .day], from: referenceNow)
        let todayYear = nowComps.year ?? 1970
        let todayMonth = nowComps.month ?? 1
        let todayDay = nowComps.day ?? 1
        let todayCivil = unixDaysFromCivilDate(year: todayYear, month: todayMonth, day: todayDay)
        let todayDayID = formatISODate(year: todayYear, month: todayMonth, day: todayDay)
        let todayWeekdayMon0 = weekdayMon0FromUnixDays(todayCivil)
        let currentWeekMondayCivil = todayCivil - Int64(todayWeekdayMon0)
        let totalDays = UsageHistoricalRhythmSnapshot.calendarCellCount // 84
        let calStartCivil = currentWeekMondayCivil - Int64((UsageHistoricalRhythmSnapshot.calendarWeekCount - 1) * 7)
        let todayOffset = Int(todayCivil - calStartCivil) // 77...83

        var dayIdxByOffset = [Int](repeating: -1, count: totalDays)
        var maxDayTokens: Int64 = 0
        var maxDayCostUSD: Decimal = .zero
        var peakDayOffset = -1
        var peakDayCost: Decimal = .zero
        var peakDayReqs = 0

        for idx in days.indices {
            let rec = days[idx]
            let offset = rec.civilDayNumber - calStartCivil
            guard offset >= 0 && offset < Int64(totalDays) else { continue }
            let intOffset = Int(offset)
            dayIdxByOffset[intOffset] = idx
            if rec.requestCount > 0 {
                let cDec = rec.pricedRequestCount > 0 ? rec.totalCostUSD.toDecimal() : .zero
                if rec.pricedRequestCount > 0 && cDec > maxDayCostUSD {
                    maxDayCostUSD = cDec
                }
                if rec.totalTokens > maxDayTokens {
                    maxDayTokens = rec.totalTokens
                    peakDayOffset = intOffset
                    peakDayCost = cDec
                    peakDayReqs = rec.requestCount
                } else if rec.totalTokens == maxDayTokens && peakDayOffset >= 0 {
                    if cDec > peakDayCost
                        || (cDec == peakDayCost && rec.requestCount > peakDayReqs)
                        || (cDec == peakDayCost && rec.requestCount == peakDayReqs && intOffset < peakDayOffset) {
                        peakDayOffset = intOffset
                        peakDayCost = cDec
                        peakDayReqs = rec.requestCount
                    }
                }
            }
        }

        let tz = calendar.timeZone
        let windowStartApprox = Date(timeIntervalSince1970: Double(calStartCivil) * 86_400.0)
        let fixedOffsetSeconds: Double? = tz.nextDaylightSavingTimeTransition(after: windowStartApprox) == nil
            ? Double(tz.secondsFromGMT(for: referenceNow))
            : nil

        var calendarCells: [UsageCalendarDayCell] = []
        calendarCells.reserveCapacity(totalDays)
        var activeFlags = [Bool](repeating: false, count: totalDays)
        var activeDayCount = 0
        var peakDayID: String? = nil

        for offset in 0..<totalDays {
            let cellCivil = calStartCivil + Int64(offset)
            let weekIndex = offset / 7
            let weekdayIndex = offset % 7
            let inWindow: Bool = {
                if cellCivil > todayCivil { return false }
                if let s = windowBounds.startCivil, cellCivil < s { return false }
                if let e = windowBounds.endCivilInclusive, cellCivil > e { return false }
                return true
            }()
            let recIdx = dayIdxByOffset[offset]
            if recIdx >= 0 {
                let rec = days[recIdx]
                let state: UsageHeatmapCellState
                let costDec: Decimal
                let costBucket: Int
                if rec.requestCount > 0 {
                    activeFlags[offset] = true
                    activeDayCount += 1
                    let bucket = max(1, intensityBucket(tokens: rec.totalTokens, maxTokens: maxDayTokens))
                    state = .active(intensityBucket: bucket)
                    costDec = rec.pricedRequestCount > 0 ? rec.totalCostUSD.toDecimal() : .zero
                    costBucket = costIntensityBucket(costUSD: costDec, maxCostUSD: maxDayCostUSD, pricedCount: rec.pricedRequestCount)
                    if offset == peakDayOffset {
                        peakDayID = rec.dayKey
                    }
                } else {
                    state = (cellCivil > todayCivil) ? .outsideWindow : .empty
                    costDec = .zero
                    costBucket = 0
                }
                calendarCells.append(
                    UsageCalendarDayCell(
                        id: rec.dayKey,
                        dayStart: rec.dayStart,
                        weekIndex: weekIndex,
                        weekdayIndex: weekdayIndex,
                        requestCount: rec.requestCount,
                        totalTokens: rec.totalTokens,
                        estimatedCostUSD: costDec,
                        state: state,
                        pricedRequestCount: rec.pricedRequestCount,
                        unpricedRequestCount: rec.unpricedRequestCount,
                        costIntensityBucket: costBucket,
                        inSelectedWindow: inWindow
                    )
                )
            } else {
                let (y, m, d) = civilDateFromUnixDays(cellCivil)
                let id = formatISODate(year: y, month: m, day: d)
                let dayStart = localMidnightDate(
                    forCivilDay: cellCivil,
                    timeZone: tz,
                    fixedOffsetSeconds: fixedOffsetSeconds
                )
                calendarCells.append(
                    UsageCalendarDayCell(
                        id: id,
                        dayStart: dayStart,
                        weekIndex: weekIndex,
                        weekdayIndex: weekdayIndex,
                        requestCount: 0,
                        totalTokens: 0,
                        estimatedCostUSD: .zero,
                        state: (cellCivil > todayCivil) ? .outsideWindow : .empty,
                        pricedRequestCount: 0,
                        unpricedRequestCount: 0,
                        costIntensityBucket: 0,
                        inSelectedWindow: inWindow
                    )
                )
            }
        }

        let clampedTodayOffset = min(max(todayOffset, 0), totalDays - 1)
        var longestStreak = 0
        var run = 0
        for i in 0...clampedTodayOffset {
            if activeFlags[i] {
                run += 1
                if run > longestStreak { longestStreak = run }
            } else {
                run = 0
            }
        }
        var currentStreak = 0
        let streakAnchor: Int?
        if activeFlags[clampedTodayOffset] {
            streakAnchor = clampedTodayOffset
        } else if clampedTodayOffset > 0 && activeFlags[clampedTodayOffset - 1] {
            streakAnchor = clampedTodayOffset - 1
        } else {
            streakAnchor = nil
        }
        if var cursor = streakAnchor {
            while cursor >= 0 && activeFlags[cursor] {
                currentStreak += 1
                cursor -= 1
            }
        }

        return UsageHistoricalRhythmSnapshot(
            weekdayHourPairs: pairCells,
            calendar12Weeks: calendarCells,
            activeDayCount12Weeks: activeDayCount,
            currentStreakDays: currentStreak,
            longestStreakDays: longestStreak,
            peakDayID12Weeks: peakDayID,
            maxDayTokens12Weeks: maxDayTokens,
            maxDayCostUSD12Weeks: maxDayCostUSD,
            peakPairID: peakPairID,
            maxPairTokens: maxPairTokens,
            maxPairCostUSD: maxPairCostUSD,
            timestampedTurnCount: timestampedTurnCount,
            referenceDayID: todayDayID
        )
    }

    /// Computes passive local rolling 5-hour burn rate from pre-sorted `epochHours` in a single
    /// zero-Dictionary O(H) pass. Disjoint 5h historical blocks prevent 1 burst from fabricating
    /// multiple baseline samples; requires `>= 3` disjoint historical blocks to emit `.calibrated`.
    internal static func computeRolling5hBurnRate(
        now: Date,
        epochHours: [EpochHourRecord]
    ) -> UsageBurnRateState {
        computeRolling5hBurnRateWithDetail(now: now, epochHours: epochHours).state
    }

    /// Computes both `UsageBurnRateState` and C4/B5 `UsageBurnRateDetail` (priced/unpriced isolation +
    /// strictly fully-priced `>= 3` historical 5h block `p90CostUSD` with fail-closed `isAboveP90Cost`).
    internal static func computeRolling5hBurnRateWithDetail(
        now: Date,
        epochHours: [EpochHourRecord]
    ) -> (state: UsageBurnRateState, detail: UsageBurnRateDetail) {
        guard !epochHours.isEmpty else {
            return (.unavailable, .unavailable)
        }

        let nowHour = epochHourIndex(for: now)
        let currentWindowStart = nowHour - 4 // inclusive 5-hour window: [nowHour - 4 ... nowHour]

        var hasNonFutureData = false
        var windowRequests = 0
        var windowPricedRequests = 0
        var windowUnpricedRequests = 0
        var windowTokens: Int64 = 0
        var windowCost = FastDecimalSum()

        let estBlockCount = max(1, epochHours.count / 5 + 1)
        var historicalBlockTokens: [Int64] = []
        historicalBlockTokens.reserveCapacity(estBlockCount)
        var historicalFullyPricedCosts: [Double] = []
        historicalFullyPricedCosts.reserveCapacity(estBlockCount)
        var activeBlockID: Int64 = Int64.min
        var activeBlockTokens: Int64 = 0
        var activeBlockPricedRequests = 0
        var activeBlockUnpricedRequests = 0
        var activeBlockCost = FastDecimalSum()
        var hasActiveBlock = false

        @inline(__always)
        func flushActiveHistoricalBlock() {
            guard hasActiveBlock else { return }
            if activeBlockTokens > 0 {
                historicalBlockTokens.append(activeBlockTokens)
            }
            if activeBlockPricedRequests > 0 && activeBlockUnpricedRequests == 0 {
                let blockCostD = activeBlockCost.toDoubleFast()
                if blockCostD.isFinite && blockCostD >= 0 {
                    historicalFullyPricedCosts.append(blockCostD)
                }
            }
        }

        for rec in epochHours {
            let h = rec.hourEpochIndex
            // Ignore future-skewed timestamps (> nowHour) so clock skew never corrupts burn rate.
            if h > nowHour {
                continue
            }
            hasNonFutureData = true

            if h >= currentWindowStart {
                windowRequests += rec.requestCount
                windowPricedRequests += rec.pricedRequestCount
                windowUnpricedRequests += rec.unpricedRequestCount
                windowTokens = UsageTokenLimits.saturatingAdd(windowTokens, rec.totalTokens)
                windowCost.add(rec.totalCostUSD)
            } else {
                let blockID = floorDiv(h - currentWindowStart, 5)
                if hasActiveBlock && blockID == activeBlockID {
                    activeBlockTokens = UsageTokenLimits.saturatingAdd(activeBlockTokens, rec.totalTokens)
                    activeBlockPricedRequests += rec.pricedRequestCount
                    activeBlockUnpricedRequests += rec.unpricedRequestCount
                    activeBlockCost.add(rec.totalCostUSD)
                } else {
                    flushActiveHistoricalBlock()
                    activeBlockID = blockID
                    activeBlockTokens = rec.totalTokens
                    activeBlockPricedRequests = rec.pricedRequestCount
                    activeBlockUnpricedRequests = rec.unpricedRequestCount
                    activeBlockCost = rec.totalCostUSD
                    hasActiveBlock = true
                }
            }
        }
        flushActiveHistoricalBlock()

        guard hasNonFutureData else {
            return (.unavailable, .unavailable)
        }

        let historicalWindowCount = historicalBlockTokens.count
        var historicalP90: Int64? = nil
        var historicalPeak: Int64? = nil
        if historicalWindowCount >= UsageDiagnosticThresholds.minHistoricalBlocksForP90 {
            historicalBlockTokens.sort()
            let peak = historicalBlockTokens[historicalWindowCount - 1]
            let pos = 0.90 * Double(historicalWindowCount - 1)
            let lo = Int(pos.rounded(.down))
            let hi = Int(pos.rounded(.up))
            let p90Val: Int64
            if lo == hi {
                p90Val = historicalBlockTokens[lo]
            } else {
                let frac = pos - Double(lo)
                let loVal = Double(historicalBlockTokens[lo])
                let hiVal = Double(historicalBlockTokens[hi])
                let interpolated = loVal + (hiVal - loVal) * frac
                p90Val = interpolated >= Double(Int64.max) ? Int64.max : max(1, Int64(interpolated.rounded()))
            }
            historicalP90 = p90Val
            historicalPeak = peak
        }

        let fullyPricedWindowCount = historicalFullyPricedCosts.count
        var p90CostUSD: Double? = nil
        var peakCostUSD: Double? = nil
        if fullyPricedWindowCount >= UsageDiagnosticThresholds.minHistoricalBlocksForP90 {
            historicalFullyPricedCosts.sort()
            peakCostUSD = historicalFullyPricedCosts[fullyPricedWindowCount - 1]
            p90CostUSD = percentile(historicalFullyPricedCosts, q: 0.90)
        }

        guard windowRequests > 0, windowTokens > 0 else {
            let quietState = UsageBurnRateState.quiet(
                historicalP90Tokens: historicalP90,
                historicalWindowCount: historicalWindowCount
            )
            let quietDetail = UsageBurnRateDetail(
                pricedRequestCount: 0,
                unpricedRequestCount: 0,
                windowCostUSD: nil,
                costPerHourUSD: nil,
                historicalFullyPricedWindowCount: fullyPricedWindowCount,
                p90CostUSD: p90CostUSD,
                peakCostUSD: peakCostUSD,
                ratioToP90Cost: nil,
                isAboveP90Cost: false
            )
            return (quietState, quietDetail)
        }

        let windowCostDec = windowCost.toDecimal()
        let tokensPerHour = windowTokens / 5
        // Exact base-10 division by 5: x / 5 == x * 0.2 (zero repeating decimal truncation).
        var costPerHourUSD = windowCostDec * Decimal(2)
        var scaledCostPerHour = Decimal()
        NSDecimalMultiplyByPowerOf10(&scaledCostPerHour, &costPerHourUSD, -1, .bankers)

        let baseline: UsageBurnRateBaseline
        if let p90 = historicalP90, let peak = historicalPeak, p90 > 0 {
            let ratio = Double(windowTokens) / Double(p90)
            let paceTier: UsageBurnPaceTier
            if ratio < 0.75 {
                paceTier = .calm
            } else if ratio <= 1.15 {
                paceTier = .elevated
            } else {
                paceTier = .surge
            }
            baseline = .calibrated(
                p90Tokens: p90,
                peakTokens: peak,
                ratioToP90: ratio,
                paceTier: paceTier
            )
        } else {
            baseline = .insufficientHistory(observedWindows: historicalWindowCount)
        }

        let activeState = UsageBurnRateState.active(
            windowTokens: windowTokens,
            windowCostUSD: windowCostDec,
            requestCount: windowRequests,
            tokensPerHour: tokensPerHour,
            costPerHourUSD: scaledCostPerHour,
            baseline: baseline
        )

        // C4 & B5 Fail-Closed cost detail:
        // - Completely unpriced current window -> windowCostUSD = nil (never report $0.00).
        // - Any unpriced turn in current window -> ratioToP90Cost = nil, isAboveP90Cost = false.
        let detailWindowCost: Decimal? = windowPricedRequests > 0 ? windowCostDec : nil
        let detailCostPerHour: Decimal? = windowPricedRequests > 0 ? scaledCostPerHour : nil
        let ratioToP90Cost: Double?
        let isAboveP90Cost: Bool
        if windowUnpricedRequests == 0,
           windowPricedRequests > 0,
           let p90Cost = p90CostUSD,
           p90Cost > 0 {
            let currentCostDouble = decimalToDouble(windowCostDec)
            let ratio = currentCostDouble / p90Cost
            ratioToP90Cost = ratio.isFinite ? ratio : nil
            isAboveP90Cost = currentCostDouble > p90Cost
        } else {
            ratioToP90Cost = nil
            isAboveP90Cost = false
        }

        let detail = UsageBurnRateDetail(
            pricedRequestCount: windowPricedRequests,
            unpricedRequestCount: windowUnpricedRequests,
            windowCostUSD: detailWindowCost,
            costPerHourUSD: detailCostPerHour,
            historicalFullyPricedWindowCount: fullyPricedWindowCount,
            p90CostUSD: p90CostUSD,
            peakCostUSD: peakCostUSD,
            ratioToP90Cost: ratioToP90Cost,
            isAboveP90Cost: isAboveP90Cost
        )

        return (activeState, detail)
    }
}

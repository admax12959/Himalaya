public import Foundation
public import HimalayaCore

/// Off-main-thread incremental statistical aggregator for Proxy Sentinel target telemetry.
///
/// Algorithmic invariants:
/// - **Monotonic Chronological Buffer**: Per-target samples stay chronologically ordered (`O(1)` amortized append
///   for monotonic timestamps, `O(log N)` binary insert for out-of-order arrivals) capped at `maxSamplesPerTarget`.
/// - **O(log N) Sorted Latency Maintenance & O(1) KPI Reads**: `Recent` (`24` samples) and sliding time windows
///   maintain a sorted latency array via binary search (`O(log N)` insert/evict), yielding `O(1)` P50, P95, jitter,
///   uptime, and coverage calculations bit-for-bit identical to `ProxySentinelAggregator`.
/// - **Epoch-Cached Axis/Tooltip Formatting**: Caches formatted labels by `(timezoneID, kind, epochBucket)` so
///   SwiftUI views perform zero `Calendar` allocations on the main thread.
public actor SentinelMetricsEngine {
    private struct SlidingStats {
        var sortedLatencies: [Int] = []
        var rtts: [Int] = []
        var jitterPairSum: Int = 0
        var okCount: Int = 0
        var sampleCount: Int = 0
        var firstTimestamp: Date?
        var lastTimestamp: Date?

        var p50Ms: Int? {
            ProxySentinelAggregator.computePercentile(sortedValues: sortedLatencies, fraction: 0.50)
        }

        var p95Ms: Int? {
            ProxySentinelAggregator.computePercentile(sortedValues: sortedLatencies, fraction: 0.95)
        }

        var jitterMs: Int? {
            guard rtts.count >= 2 else { return nil }
            return Int((Double(jitterPairSum) / Double(rtts.count - 1)).rounded())
        }

        var uptimePercent: Double? {
            guard sampleCount > 0 else { return nil }
            return (Double(okCount) / Double(sampleCount)) * 100.0
        }

        var coverageSeconds: TimeInterval {
            guard sampleCount >= 2, let firstTimestamp, let lastTimestamp else { return 0 }
            return max(0, lastTimestamp.timeIntervalSince(firstTimestamp))
        }

        mutating func reset() {
            sortedLatencies.removeAll(keepingCapacity: true)
            rtts.removeAll(keepingCapacity: true)
            jitterPairSum = 0
            okCount = 0
            sampleCount = 0
            firstTimestamp = nil
            lastTimestamp = nil
        }

        mutating func pushBack(_ sample: ProbeTargetSample, windowFirstTimestamp: Date?) {
            if sampleCount == 0 {
                firstTimestamp = sample.timestamp
            } else if let windowFirstTimestamp {
                firstTimestamp = windowFirstTimestamp
            }
            lastTimestamp = sample.timestamp
            sampleCount += 1
            if sample.status.isHealthyOrDegradedReachable {
                okCount += 1
            }
            if let ms = sample.latencyMs {
                Self.binaryInsert(ms, into: &sortedLatencies)
                if let prev = rtts.last {
                    jitterPairSum += abs(ms - prev)
                }
                rtts.append(ms)
            }
        }

        mutating func popFront(_ sample: ProbeTargetSample, nextFirstTimestamp: Date?) {
            guard sampleCount > 0 else { return }
            sampleCount -= 1
            firstTimestamp = (sampleCount > 0) ? nextFirstTimestamp : nil
            if sampleCount == 0 {
                lastTimestamp = nil
            }
            if sample.status.isHealthyOrDegradedReachable {
                okCount = max(0, okCount - 1)
            }
            if let ms = sample.latencyMs {
                Self.binaryRemove(ms, from: &sortedLatencies)
                if !rtts.isEmpty {
                    let removed = rtts.removeFirst()
                    if let next = rtts.first {
                        jitterPairSum -= abs(next - removed)
                    }
                }
            }
        }

        static func binaryInsert(_ value: Int, into array: inout [Int]) {
            var low = 0
            var high = array.count
            while low < high {
                let mid = (low + high) >> 1
                if array[mid] < value {
                    low = mid + 1
                } else {
                    high = mid
                }
            }
            array.insert(value, at: low)
        }

        static func binaryRemove(_ value: Int, from array: inout [Int]) {
            var low = 0
            var high = array.count
            while low < high {
                let mid = (low + high) >> 1
                if array[mid] < value {
                    low = mid + 1
                } else {
                    high = mid
                }
            }
            if low < array.count && array[low] == value {
                array.remove(at: low)
            }
        }
    }

    private struct TimeWindowTracker {
        var lastNow: Date?
        var startIndex: Int = 0
        var endIndex: Int = 0 // exclusive
        var stats = SlidingStats()

        mutating func invalidate() {
            lastNow = nil
            startIndex = 0
            endIndex = 0
            stats.reset()
        }
    }

    private struct RecentWindowTracker {
        var ring: [ProbeTargetSample] = []
        var stats = SlidingStats()

        mutating func invalidate() {
            ring.removeAll(keepingCapacity: true)
            stats.reset()
        }

        mutating func rebuild(from samples: [ProbeTargetSample], limit: Int) {
            ring.removeAll(keepingCapacity: true)
            stats.reset()
            let slice = samples.suffix(limit)
            ring.reserveCapacity(slice.count)
            for item in slice {
                ring.append(item)
                stats.pushBack(item, windowFirstTimestamp: ring.first?.timestamp)
            }
        }

        mutating func append(_ sample: ProbeTargetSample, limit: Int) {
            if ring.count >= limit, let evicted = ring.first {
                ring.removeFirst()
                stats.popFront(evicted, nextFirstTimestamp: ring.first?.timestamp)
            }
            ring.append(sample)
            stats.pushBack(sample, windowFirstTimestamp: ring.first?.timestamp)
        }
    }

    private struct TargetTelemetryState {
        var samples: [ProbeTargetSample] = []
        var recent = RecentWindowTracker()
        var timeTrackers: [ProxyMonitorTimeRange: TimeWindowTracker] = [:]

        mutating func appendSample(
            _ sample: ProbeTargetSample,
            now: Date,
            maxSamples: Int,
            retentionSeconds: TimeInterval?
        ) {
            let appendedAtTail: Bool
            if let last = samples.last, sample.timestamp < last.timestamp {
                appendedAtTail = false
                let insertIdx = Self.upperBound(timestamp: sample.timestamp, in: samples)
                samples.insert(sample, at: insertIdx)
            } else {
                appendedAtTail = true
                samples.append(sample)
            }

            var evictedAny = false
            if let retentionSeconds {
                let cutoff = now.addingTimeInterval(-retentionSeconds)
                while let first = samples.first, first.timestamp < cutoff {
                    samples.removeFirst()
                    evictedAny = true
                }
            }
            while samples.count > maxSamples {
                samples.removeFirst()
                evictedAny = true
            }

            if appendedAtTail && !evictedAny {
                recent.append(sample, limit: ProxyMonitorTimeRange.recentSampleLimit)
            } else {
                recent.rebuild(from: samples, limit: ProxyMonitorTimeRange.recentSampleLimit)
                for range in [ProxyMonitorTimeRange.hour1, .hours24, .days7] {
                    timeTrackers[range]?.invalidate()
                }
            }
        }

        mutating func replaceAll(_ rawSamples: [ProbeTargetSample]) {
            samples = rawSamples.sorted { $0.timestamp < $1.timestamp }
            recent.rebuild(from: samples, limit: ProxyMonitorTimeRange.recentSampleLimit)
            for range in [ProxyMonitorTimeRange.hour1, .hours24, .days7] {
                timeTrackers[range]?.invalidate()
            }
        }

        mutating func statsForWindow(
            range: ProxyMonitorTimeRange,
            now: Date
        ) -> (stats: SlidingStats, slice: ArraySlice<ProbeTargetSample>) {
            if range == .recent {
                let sliceStart = max(0, samples.count - ProxyMonitorTimeRange.recentSampleLimit)
                return (recent.stats, samples[sliceStart..<samples.count])
            }

            let windowStart = now.addingTimeInterval(-range.durationSeconds)
            var tracker = timeTrackers[range] ?? TimeWindowTracker()

            let canSlide = tracker.lastNow.map { $0 <= now } ?? false
                && tracker.startIndex <= tracker.endIndex
                && tracker.endIndex <= samples.count

            if canSlide {
                // Evict expired samples (< windowStart) BEFORE advancing endIndex so skipped old samples cannot leak.
                while tracker.startIndex < tracker.endIndex && samples[tracker.startIndex].timestamp < windowStart {
                    let expired = samples[tracker.startIndex]
                    tracker.startIndex += 1
                    let nextTS = tracker.startIndex < tracker.endIndex ? samples[tracker.startIndex].timestamp : nil
                    tracker.stats.popFront(expired, nextFirstTimestamp: nextTS)
                }
                // Advance endIndex forward for any samples <= now
                while tracker.endIndex < samples.count && samples[tracker.endIndex].timestamp <= now {
                    let s = samples[tracker.endIndex]
                    if s.timestamp >= windowStart {
                        let firstTS = tracker.stats.sampleCount == 0
                            ? s.timestamp
                            : samples[tracker.startIndex].timestamp
                        tracker.stats.pushBack(s, windowFirstTimestamp: firstTS)
                    } else {
                        tracker.startIndex = tracker.endIndex + 1
                    }
                    tracker.endIndex += 1
                }
                tracker.lastNow = now
            } else {
                tracker.invalidate()
                let lo = Self.lowerBound(timestamp: windowStart, in: samples)
                let hi = Self.upperBound(timestamp: now, in: samples)
                tracker.startIndex = lo
                tracker.endIndex = hi
                if lo < hi {
                    let firstTS = samples[lo].timestamp
                    for idx in lo..<hi {
                        tracker.stats.pushBack(samples[idx], windowFirstTimestamp: firstTS)
                    }
                }
                tracker.lastNow = now
            }

            timeTrackers[range] = tracker
            return (tracker.stats, samples[tracker.startIndex..<tracker.endIndex])
        }

        static func lowerBound(timestamp: Date, in array: [ProbeTargetSample]) -> Int {
            var low = 0
            var high = array.count
            while low < high {
                let mid = (low + high) >> 1
                if array[mid].timestamp < timestamp {
                    low = mid + 1
                } else {
                    high = mid
                }
            }
            return low
        }

        static func upperBound(timestamp: Date, in array: [ProbeTargetSample]) -> Int {
            var low = 0
            var high = array.count
            while low < high {
                let mid = (low + high) >> 1
                if array[mid].timestamp <= timestamp {
                    low = mid + 1
                } else {
                    high = mid
                }
            }
            return low
        }
    }

    private enum LabelCacheKind: Hashable {
        case axisHM
        case axisMD
        case tooltipHMS
        case tooltipMDH
    }

    private struct LabelCacheKey: Hashable {
        let kind: LabelCacheKind
        let epochBucket: Int64
    }

    private let maxSamplesPerTarget: Int
    private let retentionSeconds: TimeInterval?
    private let calendar: Calendar

    private var statesByTargetID: [String: TargetTelemetryState] = [:]
    private var cachedTimezoneIdentifier: String
    private var labelCache: [LabelCacheKey: String] = [:]

    public init(
        maxSamplesPerTarget: Int = ProxySentinelPersistedState.maxSamplesPerTarget,
        retentionSeconds: TimeInterval? = ProxySentinelPersistedState.retentionSeconds,
        calendar: Calendar = .current
    ) {
        self.maxSamplesPerTarget = max(1, maxSamplesPerTarget)
        self.retentionSeconds = retentionSeconds
        self.calendar = calendar
        self.cachedTimezoneIdentifier = calendar.timeZone.identifier
    }

    // MARK: - Hydration & Mutations

    public func hydrate(
        targets: [ProbeTarget],
        samplesByTargetID: [String: [ProbeTargetSample]],
        range: ProxyMonitorTimeRange,
        now: Date = Date()
    ) -> [String: ProxyTargetMetricsSnapshot] {
        statesByTargetID.removeAll(keepingCapacity: true)
        for (targetID, samples) in samplesByTargetID {
            var st = TargetTelemetryState()
            st.replaceAll(samples)
            statesByTargetID[targetID] = st
        }
        return snapshots(for: targets, range: range, now: now)
    }

    public func recordSample(
        _ sample: ProbeTargetSample,
        target: ProbeTarget,
        range: ProxyMonitorTimeRange,
        now: Date = Date()
    ) -> ProxyTargetMetricsSnapshot {
        var st = statesByTargetID[target.id] ?? TargetTelemetryState()
        st.appendSample(
            sample,
            now: now,
            maxSamples: maxSamplesPerTarget,
            retentionSeconds: retentionSeconds
        )
        statesByTargetID[target.id] = st
        return buildSnapshot(for: target, state: &st, range: range, now: now)
    }

    public func recordSamples(
        _ samples: [ProbeTargetSample],
        targetsByID: [String: ProbeTarget],
        range: ProxyMonitorTimeRange,
        now: Date = Date()
    ) -> [String: ProxyTargetMetricsSnapshot] {
        var dirtyIDs = Set<String>()
        for sample in samples {
            var st = statesByTargetID[sample.targetID] ?? TargetTelemetryState()
            st.appendSample(
                sample,
                now: now,
                maxSamples: maxSamplesPerTarget,
                retentionSeconds: retentionSeconds
            )
            statesByTargetID[sample.targetID] = st
            dirtyIDs.insert(sample.targetID)
        }

        var updated: [String: ProxyTargetMetricsSnapshot] = [:]
        updated.reserveCapacity(dirtyIDs.count)
        for id in dirtyIDs {
            guard let target = targetsByID[id], var st = statesByTargetID[id] else { continue }
            updated[id] = buildSnapshot(for: target, state: &st, range: range, now: now)
            statesByTargetID[id] = st
        }
        return updated
    }

    public func snapshot(
        for target: ProbeTarget,
        range: ProxyMonitorTimeRange,
        now: Date = Date()
    ) -> ProxyTargetMetricsSnapshot {
        var st = statesByTargetID[target.id] ?? TargetTelemetryState()
        let snap = buildSnapshot(for: target, state: &st, range: range, now: now)
        statesByTargetID[target.id] = st
        return snap
    }

    public func snapshots(
        for targets: [ProbeTarget],
        range: ProxyMonitorTimeRange,
        now: Date = Date()
    ) -> [String: ProxyTargetMetricsSnapshot] {
        var result: [String: ProxyTargetMetricsSnapshot] = [:]
        result.reserveCapacity(targets.count)
        for target in targets {
            result[target.id] = snapshot(for: target, range: range, now: now)
        }
        return result
    }

    public func samples(for targetID: String) -> [ProbeTargetSample] {
        statesByTargetID[targetID]?.samples ?? []
    }

    public func removeTarget(id: String) {
        statesByTargetID.removeValue(forKey: id)
    }

    public func clearHistory() {
        statesByTargetID.removeAll(keepingCapacity: true)
    }

    // MARK: - Snapshot Assembly & Epoch Label Caching

    private func buildSnapshot(
        for target: ProbeTarget,
        state: inout TargetTelemetryState,
        range: ProxyMonitorTimeRange,
        now: Date
    ) -> ProxyTargetMetricsSnapshot {
        let latest = state.samples.last
        let (stats, slice) = state.statsForWindow(range: range, now: now)
        let p50 = stats.p50Ms
        let p95 = stats.p95Ms
        let jitter = stats.jitterMs
        let uptime = stats.uptimePercent
        let coverage = stats.coverageSeconds

        let heatStrip = ProxySentinelAggregator.computeHeatStrip(
            samples: state.samples,
            now: now,
            slots: 12
        )
        let chartPoints = buildChartPoints(
            slice: slice,
            range: range,
            now: now,
            p50Ms: p50
        )
        let maxPointLatency = chartPoints.compactMap(\.latencyMs).max() ?? 0
        let chartMaxMs = ProxySentinelAggregator.computeChartMaxMs(
            maxLatencyMs: maxPointLatency,
            p95Ms: p95
        )

        return ProxyTargetMetricsSnapshot(
            target: target,
            range: range,
            latest: latest,
            p50Ms: p50,
            p95Ms: p95,
            jitterMs: jitter,
            uptimePercent: uptime,
            sampleCount: stats.sampleCount,
            coverageSeconds: coverage,
            heatStrip: heatStrip,
            chartPoints: chartPoints,
            chartMaxMs: chartMaxMs
        )
    }

    private func buildChartPoints(
        slice: ArraySlice<ProbeTargetSample>,
        range: ProxyMonitorTimeRange,
        now: Date,
        p50Ms: Int?
    ) -> [ProxyLatencyChartPoint] {
        if range == .recent {
            let count = slice.count
            var points: [ProxyLatencyChartPoint] = []
            points.reserveCapacity(count)
            for (idx, sample) in slice.enumerated() {
                let delta: Int? = {
                    guard let ms = sample.latencyMs, let p50Ms else { return nil }
                    return ms - p50Ms
                }()
                points.append(
                    ProxyLatencyChartPoint(
                        id: idx,
                        timestamp: sample.timestamp,
                        axisLabel: cachedAxisLabel(for: sample.timestamp, range: range),
                        tooltipLabel: cachedTooltipLabel(for: sample.timestamp, range: range),
                        latencyMs: sample.latencyMs,
                        deltaFromP50Ms: delta,
                        status: sample.status,
                        sampleCount: 1,
                        httpStatusCode: sample.httpStatusCode,
                        isLatest: idx == count - 1
                    )
                )
            }
            return points
        }

        let count = range.bucketCount
        let start = now.addingTimeInterval(-range.durationSeconds)
        let step = range.durationSeconds / Double(count)

        var points: [ProxyLatencyChartPoint] = []
        points.reserveCapacity(count)

        var cursor = slice.startIndex
        for idx in 0..<count {
            let bucketStart = start.addingTimeInterval(Double(idx) * step)
            let bucketEnd = start.addingTimeInterval(Double(idx + 1) * step)

            while cursor < slice.endIndex && slice[cursor].timestamp < bucketStart {
                cursor += 1
            }
            let bucketBegin = cursor
            if idx == count - 1 {
                while cursor < slice.endIndex && slice[cursor].timestamp <= bucketEnd {
                    cursor += 1
                }
            } else {
                while cursor < slice.endIndex && slice[cursor].timestamp < bucketEnd {
                    cursor += 1
                }
            }

            let inBucket = slice[bucketBegin..<cursor]
            var rttSum = 0
            var rttCount = 0
            for item in inBucket {
                if let ms = item.latencyMs {
                    rttSum += ms
                    rttCount += 1
                }
            }
            let avgMs: Int? = rttCount > 0 ? Int((Double(rttSum) / Double(rttCount)).rounded()) : nil
            let delta: Int? = {
                guard let avgMs, let p50Ms else { return nil }
                return avgMs - p50Ms
            }()
            let worst = worstStatus(in: inBucket)
            let latestStatus = inBucket.last?.httpStatusCode

            points.append(
                ProxyLatencyChartPoint(
                    id: idx,
                    timestamp: bucketEnd,
                    axisLabel: cachedAxisLabel(for: bucketEnd, range: range),
                    tooltipLabel: cachedTooltipLabel(for: bucketEnd, range: range),
                    latencyMs: avgMs,
                    deltaFromP50Ms: delta,
                    status: worst,
                    sampleCount: inBucket.count,
                    httpStatusCode: latestStatus,
                    isLatest: idx == count - 1
                )
            )
        }
        return points
    }

    private func worstStatus(in samples: ArraySlice<ProbeTargetSample>) -> ProbeTargetStatus? {
        guard !samples.isEmpty else { return nil }
        var hasHighLatency = false
        var hasRestricted = false
        for item in samples {
            switch item.status {
            case .unreachable:
                return .unreachable
            case .restricted:
                hasRestricted = true
            case .highLatency:
                hasHighLatency = true
            case .ok:
                break
            }
        }
        if hasRestricted { return .restricted }
        if hasHighLatency { return .highLatency }
        return .ok
    }

    private func cachedAxisLabel(for date: Date, range: ProxyMonitorTimeRange) -> String {
        invalidateLabelCacheIfTimezoneChanged()
        let t = date.timeIntervalSince1970
        let key: LabelCacheKey
        switch range {
        case .recent, .hour1, .hours24:
            key = LabelCacheKey(kind: .axisHM, epochBucket: Int64(floor(t / 60.0)))
        case .days7:
            key = LabelCacheKey(kind: .axisMD, epochBucket: Int64(floor(t / 3_600.0)))
        }
        if let cached = labelCache[key] {
            return cached
        }
        let formatted = ProxySentinelAggregator.formatAxisLabel(date: date, range: range, calendar: calendar)
        storeLabel(formatted, for: key)
        return formatted
    }

    private func cachedTooltipLabel(for date: Date, range: ProxyMonitorTimeRange) -> String {
        invalidateLabelCacheIfTimezoneChanged()
        let t = date.timeIntervalSince1970
        let key: LabelCacheKey
        switch range {
        case .recent:
            key = LabelCacheKey(kind: .tooltipHMS, epochBucket: Int64(floor(t)))
        case .hour1, .hours24:
            key = LabelCacheKey(kind: .axisHM, epochBucket: Int64(floor(t / 60.0)))
        case .days7:
            key = LabelCacheKey(kind: .tooltipMDH, epochBucket: Int64(floor(t / 3_600.0)))
        }
        if let cached = labelCache[key] {
            return cached
        }
        let formatted = ProxySentinelAggregator.formatTooltipLabel(date: date, range: range, calendar: calendar)
        storeLabel(formatted, for: key)
        return formatted
    }

    private func invalidateLabelCacheIfTimezoneChanged() {
        let currentTZ = calendar.timeZone.identifier
        if currentTZ != cachedTimezoneIdentifier {
            cachedTimezoneIdentifier = currentTZ
            labelCache.removeAll(keepingCapacity: true)
        }
    }

    private func storeLabel(_ value: String, for key: LabelCacheKey) {
        if labelCache.count >= 1024 {
            labelCache.removeAll(keepingCapacity: true)
        }
        labelCache[key] = value
    }
}

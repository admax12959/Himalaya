public import Foundation

/// Pure, deterministic in-memory aggregator computing Antigravity token totals, cache hit rates,
/// weighted decode/E2E throughput, exact median TTFT, daily buckets, and exact `Decimal` USD costs.
public enum UsageAggregator {
    /// Default prompt token threshold for tiered long-context pricing when a model omits `contextThresholdTokens`.
    public static let defaultContextThresholdTokens: Int64 = 200_000

    /// Minimum output tokens required for a native-timing step to qualify for decode speed aggregation.
    public static let minimumSpeedOutputTokens: Int64 = 32

    /// Minimum pure streaming duration (ms) required for a native-timing step to qualify for decode speed.
    public static let minimumSpeedStreamingMs: Int64 = 400

    /// Upper plausibility bound (tok/s) rejecting gRPC trailing-buffer flush spikes.
    public static let maximumPlausibleStepTokensPerSecond: Double = 2_500.0

    /// Fallback multiplier for 1-hour cache writes relative to 5-minute cache writes (`1.6x`).
    public static let cacheWrite1hFallbackMultiplier: Decimal = Decimal(string: "1.6", locale: Locale(identifier: "en_US_POSIX"))!

    private static let tokensPerMillion = Decimal(1_000_000)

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
        let totalPrompt = turn.totalPromptTokens
        let threshold = pricing.contextThresholdTokens ?? defaultContextThresholdTokens
        let useAbove = pricing.aboveThreshold != nil && totalPrompt > threshold

        let base = pricing.baseRates
        let inputRate: Decimal
        let outputRate: Decimal
        let cacheReadRate: Decimal
        let cacheWrite5mRate: Decimal
        let cacheWrite1hRate: Decimal

        if useAbove, let above = pricing.aboveThreshold {
            inputRate = above.inputPerMillion
            outputRate = above.outputPerMillion

            if let aboveCR = above.cacheReadPerMillion {
                cacheReadRate = aboveCR
            } else if let baseCR = base.cacheReadPerMillion {
                if base.inputPerMillion > 0 {
                    cacheReadRate = baseCR * (above.inputPerMillion / base.inputPerMillion)
                } else {
                    cacheReadRate = baseCR
                }
            } else {
                cacheReadRate = 0
            }

            if let aboveCW5 = above.cacheWrite5mPerMillion {
                cacheWrite5mRate = aboveCW5
            } else if let baseCW5 = base.cacheWrite5mPerMillion {
                if base.inputPerMillion > 0 {
                    cacheWrite5mRate = baseCW5 * (above.inputPerMillion / base.inputPerMillion)
                } else {
                    cacheWrite5mRate = baseCW5
                }
            } else {
                cacheWrite5mRate = 0
            }

            if let aboveCW1h = above.cacheWrite1hPerMillion {
                cacheWrite1hRate = aboveCW1h
            } else if cacheWrite5mRate > 0 {
                cacheWrite1hRate = cacheWrite5mRate * cacheWrite1hFallbackMultiplier
            } else if let baseCW1h = base.cacheWrite1hPerMillion {
                if base.inputPerMillion > 0 {
                    cacheWrite1hRate = baseCW1h * (above.inputPerMillion / base.inputPerMillion)
                } else {
                    cacheWrite1hRate = baseCW1h
                }
            } else {
                cacheWrite1hRate = 0
            }
        } else {
            inputRate = base.inputPerMillion
            outputRate = base.outputPerMillion
            cacheReadRate = base.cacheReadPerMillion ?? 0
            cacheWrite5mRate = base.cacheWrite5mPerMillion ?? 0
            if let explicit1h = base.cacheWrite1hPerMillion {
                cacheWrite1hRate = explicit1h
            } else if cacheWrite5mRate > 0 {
                cacheWrite1hRate = cacheWrite5mRate * cacheWrite1hFallbackMultiplier
            } else {
                cacheWrite1hRate = 0
            }
        }

        let inputUSD = (Decimal(UsageTokenLimits.clampField(turn.inputTokens)) * inputRate) / tokensPerMillion
        let outputUSD = (Decimal(UsageTokenLimits.clampField(turn.outputTokens)) * outputRate) / tokensPerMillion
        let cacheReadUSD = (Decimal(UsageTokenLimits.clampField(turn.cacheReadTokens)) * cacheReadRate) / tokensPerMillion
        let cacheWrite5mUSD = (Decimal(UsageTokenLimits.clampField(turn.cacheWriteTokens)) * cacheWrite5mRate) / tokensPerMillion
        let cacheWrite1hUSD = (Decimal(UsageTokenLimits.clampField(turn.cacheWrite1hTokens)) * cacheWrite1hRate) / tokensPerMillion
        let totalUSD = inputUSD + outputUSD + cacheReadUSD + cacheWrite5mUSD + cacheWrite1hUSD

        return TurnCostBreakdown(
            totalUSD: totalUSD,
            inputUSD: inputUSD,
            outputUSD: outputUSD,
            cacheReadUSD: cacheReadUSD,
            cacheWrite5mUSD: cacheWrite5mUSD,
            cacheWrite1hUSD: cacheWrite1hUSD,
            usedAboveThresholdRates: useAbove,
            provenance: pricing.provenance
        )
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

    /// Aggregates raw usage turns against the active `PricingCatalog` and `UsageTimeRange`.
    /// Pure, side-effect-free, and permutation-invariant.
    public static func aggregate(
        turns: [RawUsageTurn],
        catalog: PricingCatalog,
        timeRange: UsageTimeRange,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> UsageAggregateSnapshot {
        let deduplicated = deduplicateTurns(turns)
        let cutoff = timeRange.cutoffDate(relativeTo: now)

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
        var overallTTFTSamples: [Int64] = []

        var modelAccumulators: [String: ModelAccumulator] = [:]
        var dailyAccumulators: [String: DailyAccumulator] = [:]

        for turn in deduplicated {
            if turn.isEmptyUsage {
                continue
            }

            if let cutoff {
                guard let ts = turn.timestamp, ts >= cutoff else {
                    continue
                }
            }

            let normalized = ModelIDNormalizer.normalize(
                rawModelID: turn.rawModelID,
                displayLabel: turn.displayLabel
            )
            let familyID = normalized.canonicalFamilyID

            let resolvedPricing = catalog.resolvePricing(
                for: turn.rawModelID,
                displayLabel: turn.displayLabel,
                at: turn.timestamp
            )
            let costBreakdown: TurnCostBreakdown = {
                if let resolvedPricing {
                    return costForTurn(turn, resolvedPricing: resolvedPricing)
                }
                return .unpriced
            }()

            let input = UsageTokenLimits.clampField(turn.inputTokens)
            let output = UsageTokenLimits.clampField(turn.outputTokens)
            let thinking = UsageTokenLimits.clampField(turn.thinkingTokens ?? 0)
            let cacheRead = UsageTokenLimits.clampField(turn.cacheReadTokens)
            let cacheWrite5m = UsageTokenLimits.clampField(turn.cacheWriteTokens)
            let cacheWrite1h = UsageTokenLimits.clampField(turn.cacheWrite1hTokens)

            totalRequests += 1
            totalInputTokens = UsageTokenLimits.saturatingAdd(totalInputTokens, input)
            totalOutputTokens = UsageTokenLimits.saturatingAdd(totalOutputTokens, output)
            totalThinkingTokens = UsageTokenLimits.saturatingAdd(totalThinkingTokens, thinking)
            totalCacheReadTokens = UsageTokenLimits.saturatingAdd(totalCacheReadTokens, cacheRead)
            totalCacheWrite5mTokens = UsageTokenLimits.saturatingAdd(totalCacheWrite5mTokens, cacheWrite5m)
            totalCacheWrite1hTokens = UsageTokenLimits.saturatingAdd(totalCacheWrite1hTokens, cacheWrite1h)

            if let turnUSD = costBreakdown.totalUSD {
                pricedRequests += 1
                totalCostUSD += turnUSD
            } else {
                unpricedRequests += 1
            }

            // Native timing speed & TTFT eligibility
            let qualifiedStreamingMs: Int64? = {
                guard turn.hasNativeTiming,
                      output >= minimumSpeedOutputTokens,
                      let streamingMs = turn.streamingMs,
                      streamingMs >= minimumSpeedStreamingMs else {
                    return nil
                }
                let stepTPS = Double(output) / (Double(streamingMs) / 1_000.0)
                guard stepTPS <= maximumPlausibleStepTokensPerSecond else {
                    return nil
                }
                return streamingMs
            }()

            let validTTFTMs: Int64? = {
                guard turn.hasNativeTiming,
                      let ttft = turn.ttftMs,
                      ttft >= 0 else {
                    return nil
                }
                return ttft
            }()

            if let streamingMs = qualifiedStreamingMs {
                overallDecodeOutputSum = UsageTokenLimits.saturatingAdd(overallDecodeOutputSum, output)
                overallDecodeStreamingMsSum = UsageTokenLimits.saturatingAdd(overallDecodeStreamingMsSum, streamingMs)
                if let ttft = validTTFTMs {
                    overallE2EOutputSum = UsageTokenLimits.saturatingAdd(overallE2EOutputSum, output)
                    let e2eStepMs = UsageTokenLimits.saturatingAdd(ttft, streamingMs)
                    overallE2ETotalMsSum = UsageTokenLimits.saturatingAdd(overallE2ETotalMsSum, e2eStepMs)
                }
            }
            if let ttft = validTTFTMs {
                overallTTFTSamples.append(ttft)
            }

            // Per-model accumulation keyed strictly by canonicalFamilyID
            var modelAcc = modelAccumulators[familyID] ?? ModelAccumulator(
                canonicalFamilyID: familyID,
                defaultDisplayName: normalized.canonicalDisplayName ?? ModelIDNormalizer.displayName(for: familyID),
                defaultProviderID: normalized.preferredProviders.first
            )
            modelAcc.requestCount += 1
            modelAcc.inputTokens = UsageTokenLimits.saturatingAdd(modelAcc.inputTokens, input)
            modelAcc.outputTokens = UsageTokenLimits.saturatingAdd(modelAcc.outputTokens, output)
            modelAcc.thinkingTokens = UsageTokenLimits.saturatingAdd(modelAcc.thinkingTokens, thinking)
            modelAcc.cacheReadTokens = UsageTokenLimits.saturatingAdd(modelAcc.cacheReadTokens, cacheRead)
            modelAcc.cacheWrite5mTokens = UsageTokenLimits.saturatingAdd(modelAcc.cacheWrite5mTokens, cacheWrite5m)
            modelAcc.cacheWrite1hTokens = UsageTokenLimits.saturatingAdd(modelAcc.cacheWrite1hTokens, cacheWrite1h)
            if cacheRead > 0 || cacheWrite5m > 0 || cacheWrite1h > 0 {
                modelAcc.hasCacheActivity = true
            }
            if turn.hasExplicitCacheFields {
                modelAcc.hasExplicitCacheFields = true
            }
            if let streamingMs = qualifiedStreamingMs {
                modelAcc.decodeOutputSum = UsageTokenLimits.saturatingAdd(modelAcc.decodeOutputSum, output)
                modelAcc.decodeStreamingMsSum = UsageTokenLimits.saturatingAdd(modelAcc.decodeStreamingMsSum, streamingMs)
                modelAcc.speedSampleCount += 1
                if let ttft = validTTFTMs {
                    modelAcc.e2eOutputSum = UsageTokenLimits.saturatingAdd(modelAcc.e2eOutputSum, output)
                    let e2eStepMs = UsageTokenLimits.saturatingAdd(ttft, streamingMs)
                    modelAcc.e2eTotalMsSum = UsageTokenLimits.saturatingAdd(modelAcc.e2eTotalMsSum, e2eStepMs)
                }
            }
            if let ttft = validTTFTMs {
                modelAcc.ttftSamples.append(ttft)
            }
            if let turnUSD = costBreakdown.totalUSD, let tier = costBreakdown.provenance.sourceTier {
                modelAcc.totalCostUSD += turnUSD
                modelAcc.pricedRequestCount += 1
                modelAcc.observedTiers.insert(tier)
                if let ts = turn.timestamp {
                    if let existingLatest = modelAcc.latestPricedTimestamp {
                        if ts > existingLatest {
                            modelAcc.latestPricedTimestamp = ts
                        }
                    } else {
                        modelAcc.latestPricedTimestamp = ts
                    }
                }
                if let resolvedPricing {
                    if let resolvedDisplay = resolvedPricing.displayName, !resolvedDisplay.isEmpty {
                        modelAcc.resolvedDisplayNames.insert(resolvedDisplay)
                    }
                    modelAcc.resolvedProviderIDs.insert(resolvedPricing.matchedProviderID)
                }
            } else {
                modelAcc.unpricedRequestCount += 1
            }
            modelAccumulators[familyID] = modelAcc

            // Daily bucket accumulation (only for turns with valid timestamps)
            if let ts = turn.timestamp {
                let (dayKey, dayStart) = makeDayKey(for: ts, calendar: calendar)
                var dayAcc = dailyAccumulators[dayKey] ?? DailyAccumulator(dayKey: dayKey, dayStart: dayStart)
                let turnCacheWrite = UsageTokenLimits.saturatingAdd(cacheWrite5m, cacheWrite1h)
                let turnPromptA = UsageTokenLimits.saturatingAdd(input, cacheRead)
                let turnPrompt = UsageTokenLimits.saturatingAdd(turnPromptA, turnCacheWrite)
                let turnTotal = UsageTokenLimits.saturatingAdd(turnPrompt, output)
                dayAcc.requestCount += 1
                dayAcc.inputTokens = UsageTokenLimits.saturatingAdd(dayAcc.inputTokens, input)
                dayAcc.outputTokens = UsageTokenLimits.saturatingAdd(dayAcc.outputTokens, output)
                dayAcc.cacheReadTokens = UsageTokenLimits.saturatingAdd(dayAcc.cacheReadTokens, cacheRead)
                dayAcc.cacheWriteTokens = UsageTokenLimits.saturatingAdd(dayAcc.cacheWriteTokens, turnCacheWrite)
                dayAcc.totalTokens = UsageTokenLimits.saturatingAdd(dayAcc.totalTokens, turnTotal)
                if let turnUSD = costBreakdown.totalUSD {
                    dayAcc.totalCostUSD += turnUSD
                    dayAcc.pricedRequestCount += 1
                } else {
                    dayAcc.unpricedRequestCount += 1
                }
                dailyAccumulators[dayKey] = dayAcc
            }
        }

        // Finalize per-model summaries and compute caching-applicable overall cache hit rate.
        var overallCacheEligibleRead: Int64 = 0
        var overallCacheEligiblePrompt: Int64 = 0
        var summaries: [ModelUsageSummary] = []
        summaries.reserveCapacity(modelAccumulators.count)

        for acc in modelAccumulators.values {
            let promptA = UsageTokenLimits.saturatingAdd(acc.inputTokens, acc.cacheReadTokens)
            let promptB = UsageTokenLimits.saturatingAdd(acc.cacheWrite5mTokens, acc.cacheWrite1hTokens)
            let groupPrompt = UsageTokenLimits.saturatingAdd(promptA, promptB)
            let cachingApplicable = ModelIDNormalizer.supportsContextCaching(canonicalFamilyID: acc.canonicalFamilyID)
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

            let medianTTFT = exactMedian(of: acc.ttftSamples)
            let provenance = summarizeProvenance(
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
                    medianTTFTMs: medianTTFT,
                    speedSampleCount: acc.speedSampleCount,
                    ttftSampleCount: acc.ttftSamples.count,
                    totalCostUSD: acc.pricedRequestCount > 0 ? acc.totalCostUSD : nil,
                    pricedRequestCount: acc.pricedRequestCount,
                    unpricedRequestCount: acc.unpricedRequestCount,
                    costProvenance: provenance,
                    latestPricedTimestamp: acc.latestPricedTimestamp
                )
            )
        }

        let sortedModels = sortModels(summaries, by: .costDescending)

        let dailyBuckets = dailyAccumulators.values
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

        let overallCacheHitRate: Double? = overallCacheEligiblePrompt > 0
            ? Double(overallCacheEligibleRead) / Double(overallCacheEligiblePrompt)
            : nil

        let overallDecodeTPS: Double? = overallDecodeStreamingMsSum > 0
            ? Double(overallDecodeOutputSum) / (Double(overallDecodeStreamingMsSum) / 1_000.0)
            : nil

        let overallE2ETPS: Double? = overallE2ETotalMsSum > 0
            ? Double(overallE2EOutputSum) / (Double(overallE2ETotalMsSum) / 1_000.0)
            : nil

        let overallMedianTTFT = exactMedian(of: overallTTFTSamples)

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
            medianTTFTMs: overallMedianTTFT,
            totalCostUSD: totalCostUSD,
            models: sortedModels,
            dailyBuckets: dailyBuckets
        )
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
    public static func exactMedian(of samples: [Int64]) -> Double? {
        guard !samples.isEmpty else { return nil }
        let sorted = samples.sorted()
        let count = sorted.count
        if count % 2 == 1 {
            return Double(sorted[count / 2])
        } else {
            let lower = sorted[(count / 2) - 1]
            let upper = sorted[count / 2]
            return (Double(lower) + Double(upper)) / 2.0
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

    private static func makeDayKey(for date: Date, calendar: Calendar) -> (String, Date) {
        let comps = calendar.dateComponents([.year, .month, .day], from: date)
        let year = comps.year ?? 1970
        let month = comps.month ?? 1
        let day = comps.day ?? 1
        let key = "\(padded4(year))-\(padded2(month))-\(padded2(day))"
        let start = calendar.startOfDay(for: date)
        return (key, start)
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

    private struct ModelAccumulator {
        let canonicalFamilyID: String
        let defaultDisplayName: String
        let defaultProviderID: String?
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
        var ttftSamples: [Int64] = []
        var totalCostUSD: Decimal = 0
        var pricedRequestCount: Int = 0
        var unpricedRequestCount: Int = 0
        var observedTiers: Set<PricingSourceTier> = []
        var latestPricedTimestamp: Date? = nil
    }

    private struct DailyAccumulator {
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
}

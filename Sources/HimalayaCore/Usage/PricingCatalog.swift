public import Foundation

/// Errors thrown while parsing remote pricing catalog feeds.
public enum PricingCatalogParseError: Error, Sendable, Equatable {
    case emptyPayload
    case invalidJSON
}

/// Compact, first-party-only dynamic model pricing catalog (`Sendable`, `Equatable`, `Hashable`, `Codable`).
///
/// Designed for:
/// - O(1) per-model lookup respecting first-party provider priority and effective-date `RateSchedule`s.
/// - Selective 5-provider decoding of `models.dev` straight to `Decimal` (zero `Double` conversion).
/// - Strict whitelisted `LiteLLM` ingestion rejecting regional markup and `$0` subscription keys.
/// - Anti-shrinkage validation (`isPlausibleRefresh`) and fallback merging (`mergingFallbackPricing`).
public struct PricingCatalog: Sendable, Equatable, Hashable, Codable {
    public static let currentSchemaVersion: Int = 1

    public let schemaVersion: Int
    public let generatedAt: Date
    public let primarySource: PricingSourceTier
    public let entriesByProvider: [String: [String: ModelPricingEntry]]

    public init(
        schemaVersion: Int = PricingCatalog.currentSchemaVersion,
        generatedAt: Date,
        primarySource: PricingSourceTier,
        entriesByProvider: [String: [String: ModelPricingEntry]]
    ) {
        self.schemaVersion = schemaVersion
        self.generatedAt = generatedAt
        self.primarySource = primarySource
        self.entriesByProvider = entriesByProvider
    }

    public var totalModelCount: Int {
        entriesByProvider.values.reduce(0) { $0 + $1.count }
    }

    public var providerIDs: Set<String> {
        Set(entriesByProvider.keys)
    }

    public func entry(providerID: String, modelID: String) -> ModelPricingEntry? {
        entriesByProvider[providerID.lowercased()]?[modelID.lowercased()]
    }

    /// Anti-shrinkage sanity gate: a remote catalog refresh is ONLY plausible when BOTH
    /// Anthropic and Google first-party providers contain at least one valid, non-zero priced model.
    public func isPlausibleRefresh() -> Bool {
        let anthropicCount = countValidPricedModels(in: ["anthropic", "google-vertex-anthropic"])
        let googleCount = countValidPricedModels(in: ["google", "google-vertex"])
        return anthropicCount >= 1 && googleCount >= 1
    }

    /// Merges fallback entries (e.g. previous cached catalog or `BundledPricingSnapshot.defaultCatalog`)
    /// so retired/omitted models (such as `claude-sonnet-4-5`) and historical `effectiveDateSchedules`
    /// never vanish after an upstream refresh.
    public func mergingFallbackPricing(from fallback: PricingCatalog) -> PricingCatalog {
        var merged = entriesByProvider

        for (providerID, fallbackModels) in fallback.entriesByProvider {
            var providerBucket = merged[providerID] ?? [:]

            for (modelKey, fallbackEntry) in fallbackModels {
                if let existing = providerBucket[modelKey] {
                    let mergedSchedules: [EffectiveDateRateSchedule]
                    if existing.effectiveDateSchedules.isEmpty {
                        if existing.sourceTier == .bundled {
                            mergedSchedules = fallbackEntry.effectiveDateSchedules
                        } else {
                            // Carry over ONLY already-occurred historical windows (`effectiveUntil != nil && effectiveUntil <= generatedAt`)
                            // so future bundled schedules never hijack live remote pricing catalogs.
                            mergedSchedules = fallbackEntry.effectiveDateSchedules.filter { schedule in
                                guard let until = schedule.effectiveUntil else { return false }
                                return until <= generatedAt
                            }
                        }
                    } else {
                        mergedSchedules = existing.effectiveDateSchedules
                    }

                    let mergedDisplayName = existing.displayName ?? fallbackEntry.displayName

                    // Carry over 1h cache write rate ONLY when base input & 5m write rates match exactly
                    // (e.g. models.dev lacks `cache_write_1h` while LiteLLM / bundled have it).
                    let mergedBaseRates: ModelPricingTierRates = {
                        guard existing.baseRates.cacheWrite1hPerMillion == nil,
                              let fallback1h = fallbackEntry.baseRates.cacheWrite1hPerMillion,
                              existing.baseRates.inputPerMillion == fallbackEntry.baseRates.inputPerMillion,
                              existing.baseRates.cacheWrite5mPerMillion == fallbackEntry.baseRates.cacheWrite5mPerMillion else {
                            return existing.baseRates
                        }
                        return ModelPricingTierRates(
                            inputPerMillion: existing.baseRates.inputPerMillion,
                            outputPerMillion: existing.baseRates.outputPerMillion,
                            cacheReadPerMillion: existing.baseRates.cacheReadPerMillion,
                            cacheWrite5mPerMillion: existing.baseRates.cacheWrite5mPerMillion,
                            cacheWrite1hPerMillion: fallback1h
                        )
                    }()

                    if mergedSchedules != existing.effectiveDateSchedules
                        || mergedDisplayName != existing.displayName
                        || mergedBaseRates != existing.baseRates {
                        providerBucket[modelKey] = ModelPricingEntry(
                            providerID: existing.providerID,
                            modelID: existing.modelID,
                            displayName: mergedDisplayName,
                            baseRates: mergedBaseRates,
                            contextThresholdTokens: existing.contextThresholdTokens,
                            aboveThreshold: existing.aboveThreshold,
                            contextWindowTokens: existing.contextWindowTokens ?? fallbackEntry.contextWindowTokens,
                            effectiveDateSchedules: mergedSchedules,
                            sourceTier: existing.sourceTier
                        )
                    }
                } else {
                    providerBucket[modelKey] = fallbackEntry
                }
            }

            merged[providerID] = providerBucket
        }

        return PricingCatalog(
            schemaVersion: schemaVersion,
            generatedAt: generatedAt,
            primarySource: primarySource,
            entriesByProvider: merged
        )
    }

    /// Pre-resolved effective per-1M token rates for a single pricing tier (base or above-threshold),
    /// with proportional cache fallbacks and `1.6x` 1h cache write fallbacks computed once per model.
    internal struct EffectiveTierRates: Sendable {
        let inputRate: Decimal
        let outputRate: Decimal
        let cacheReadRate: Decimal
        let cacheWrite5mRate: Decimal
        let cacheWrite1hRate: Decimal

        static func base(from base: ModelPricingTierRates) -> EffectiveTierRates {
            let cw5 = base.cacheWrite5mPerMillion ?? 0
            let cw1h: Decimal
            if let explicit1h = base.cacheWrite1hPerMillion {
                cw1h = explicit1h
            } else if cw5 > 0 {
                cw1h = cw5 * UsageAggregator.cacheWrite1hFallbackMultiplier
            } else {
                cw1h = 0
            }
            return EffectiveTierRates(
                inputRate: base.inputPerMillion,
                outputRate: base.outputPerMillion,
                cacheReadRate: base.cacheReadPerMillion ?? 0,
                cacheWrite5mRate: cw5,
                cacheWrite1hRate: cw1h
            )
        }

        static func aboveThreshold(
            base: ModelPricingTierRates,
            above: ModelPricingTierRates
        ) -> EffectiveTierRates {
            let inputRatio: Decimal? = base.inputPerMillion > 0
                ? (above.inputPerMillion / base.inputPerMillion)
                : nil

            let cacheReadRate: Decimal
            if let aboveCR = above.cacheReadPerMillion {
                cacheReadRate = aboveCR
            } else if let baseCR = base.cacheReadPerMillion {
                cacheReadRate = inputRatio.map { baseCR * $0 } ?? baseCR
            } else {
                cacheReadRate = 0
            }

            let cacheWrite5mRate: Decimal
            if let aboveCW5 = above.cacheWrite5mPerMillion {
                cacheWrite5mRate = aboveCW5
            } else if let baseCW5 = base.cacheWrite5mPerMillion {
                cacheWrite5mRate = inputRatio.map { baseCW5 * $0 } ?? baseCW5
            } else {
                cacheWrite5mRate = 0
            }

            let cacheWrite1hRate: Decimal
            if let aboveCW1h = above.cacheWrite1hPerMillion {
                cacheWrite1hRate = aboveCW1h
            } else if cacheWrite5mRate > 0 {
                cacheWrite1hRate = cacheWrite5mRate * UsageAggregator.cacheWrite1hFallbackMultiplier
            } else if let baseCW1h = base.cacheWrite1hPerMillion {
                cacheWrite1hRate = inputRatio.map { baseCW1h * $0 } ?? baseCW1h
            } else {
                cacheWrite1hRate = 0
            }

            return EffectiveTierRates(
                inputRate: above.inputPerMillion,
                outputRate: above.outputPerMillion,
                cacheReadRate: cacheReadRate,
                cacheWrite5mRate: cacheWrite5mRate,
                cacheWrite1hRate: cacheWrite1hRate
            )
        }
    }

    /// Pre-compiled pricing resolution bundling `ResolvedModelPricing` with precomputed base/above-threshold rates.
    internal struct PreparedPricingOutcome: Sendable {
        let resolved: ResolvedModelPricing
        let contextThresholdTokens: Int64
        let baseEffectiveRates: EffectiveTierRates
        let aboveEffectiveRates: EffectiveTierRates?

        init(resolved: ResolvedModelPricing) {
            self.resolved = resolved
            self.contextThresholdTokens = resolved.contextThresholdTokens ?? UsageAggregator.defaultContextThresholdTokens
            self.baseEffectiveRates = EffectiveTierRates.base(from: resolved.baseRates)
            self.aboveEffectiveRates = resolved.aboveThreshold.map {
                EffectiveTierRates.aboveThreshold(base: resolved.baseRates, above: $0)
            }
        }
    }

    internal struct PreparedScheduleEntry: Sendable {
        let schedule: EffectiveDateRateSchedule
        let outcome: PreparedPricingOutcome
    }

    /// Pre-resolved model pricing handle enabling O(1) per-turn pricing lookup across large turn batches
    /// while remaining 100% exact for sub-second `EffectiveDateRateSchedule` boundaries.
    internal struct PreparedModelPricing: Sendable {
        let canonicalKey: String
        let entry: ModelPricingEntry
        let displayName: String?
        let preparedSchedules: [PreparedScheduleEntry]
        let defaultOutcome: PreparedPricingOutcome

        func resolveOutcome(at timestamp: Date?) -> PreparedPricingOutcome {
            if let timestamp, !preparedSchedules.isEmpty {
                for item in preparedSchedules where item.schedule.matches(timestamp: timestamp) {
                    return item.outcome
                }
            }
            return defaultOutcome
        }

        func resolve(at timestamp: Date?) -> ResolvedModelPricing {
            resolveOutcome(at: timestamp).resolved
        }
    }

    internal func preparePricing(
        for normalized: NormalizedModelID,
        fallbackSchedules: [String: [EffectiveDateRateSchedule]] = BundledPricingSnapshot.historicalRateSchedules
    ) -> PreparedModelPricing? {
        guard !normalized.isDenylisted, !normalized.preferredProviders.isEmpty else {
            return nil
        }

        let canonicalKey = normalized.canonicalFamilyID

        var matchedEntry: ModelPricingEntry?
        for provider in normalized.preferredProviders {
            guard let models = entriesByProvider[provider] else { continue }
            if let exact = models[canonicalKey], exact.baseRates.isValid, !exact.baseRates.isZeroPriced {
                matchedEntry = exact
                break
            }
            if let defaultTagged = models["\(canonicalKey)@default"],
               defaultTagged.baseRates.isValid,
               !defaultTagged.baseRates.isZeroPriced {
                matchedEntry = defaultTagged
                break
            }
        }

        guard let entry = matchedEntry else {
            return nil
        }

        let rawSchedules = entry.effectiveDateSchedules.isEmpty
            ? (fallbackSchedules[canonicalKey] ?? [])
            : entry.effectiveDateSchedules

        let resolvedDisplayName = entry.displayName ?? normalized.canonicalDisplayName
        var preparedSchedules: [PreparedScheduleEntry] = []
        if !rawSchedules.isEmpty {
            preparedSchedules.reserveCapacity(rawSchedules.count)
            for schedule in rawSchedules {
                if schedule.effectiveUntil == nil {
                    guard entry.sourceTier == .bundled else { continue }
                } else if entry.sourceTier != .bundled, let until = schedule.effectiveUntil, until > generatedAt {
                    continue
                }
                guard schedule.baseRates.isValid else { continue }
                let schedResolved = ResolvedModelPricing(
                    canonicalFamilyID: canonicalKey,
                    matchedProviderID: entry.providerID,
                    matchedModelID: entry.modelID,
                    displayName: resolvedDisplayName,
                    baseRates: schedule.baseRates,
                    contextThresholdTokens: schedule.contextThresholdTokens ?? entry.contextThresholdTokens,
                    aboveThreshold: schedule.aboveThreshold ?? entry.aboveThreshold,
                    provenance: .priced(.rateSchedule)
                )
                preparedSchedules.append(
                    PreparedScheduleEntry(
                        schedule: schedule,
                        outcome: PreparedPricingOutcome(resolved: schedResolved)
                    )
                )
            }
        }

        let defaultResolved = ResolvedModelPricing(
            canonicalFamilyID: canonicalKey,
            matchedProviderID: entry.providerID,
            matchedModelID: entry.modelID,
            displayName: resolvedDisplayName,
            baseRates: entry.baseRates,
            contextThresholdTokens: entry.contextThresholdTokens,
            aboveThreshold: entry.aboveThreshold,
            provenance: .priced(entry.sourceTier)
        )

        return PreparedModelPricing(
            canonicalKey: canonicalKey,
            entry: entry,
            displayName: resolvedDisplayName,
            preparedSchedules: preparedSchedules,
            defaultOutcome: PreparedPricingOutcome(resolved: defaultResolved)
        )
    }

    /// Resolves effective pricing for a raw model ID (and optional displayLabel fallback when denylisted)
    /// at the turn's timestamp, honoring effective-date `RateSchedule`s and first-party provider priority.
    public func resolvePricing(
        for rawModelID: String,
        displayLabel: String? = nil,
        at timestamp: Date? = nil,
        fallbackSchedules: [String: [EffectiveDateRateSchedule]] = BundledPricingSnapshot.historicalRateSchedules
    ) -> ResolvedModelPricing? {
        let normalized = ModelIDNormalizer.normalize(rawModelID: rawModelID, displayLabel: displayLabel)
        return preparePricing(for: normalized, fallbackSchedules: fallbackSchedules)?.resolve(at: timestamp)
    }

    // MARK: - models.dev Selective 5-Provider Parser

    /// Decodes ONLY the 5 allowed first-party providers from `models.dev/api.json` directly into
    /// exact `Decimal` rates (zero `Double` conversion), rejecting `NaN`, negative, and `$0` entries.
    public static func parseModelsDevJSON(
        _ data: Data,
        generatedAt: Date = Date()
    ) throws -> PricingCatalog {
        guard !data.isEmpty else {
            throw PricingCatalogParseError.emptyPayload
        }

        let decoded: ModelsDevRootPayload
        do {
            decoded = try JSONDecoder().decode(ModelsDevRootPayload.self, from: data)
        } catch {
            throw PricingCatalogParseError.invalidJSON
        }

        var entriesByProvider: [String: [String: ModelPricingEntry]] = [:]

        for (providerID, providerPayload) in decoded.providers {
            guard let models = providerPayload.models else { continue }
            var providerBucket: [String: ModelPricingEntry] = [:]

            for (rawModelKey, modelPayload) in models {
                let lowerKey = rawModelKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard !lowerKey.isEmpty,
                      !ModelIDNormalizer.isSubscriptionOrFreeKey(lowerKey),
                      !ModelIDNormalizer.hasRegionalMarkupPrefix(lowerKey),
                      let cost = modelPayload.cost else {
                    continue
                }

                guard let baseRates = buildRates(
                    input: cost.input,
                    output: cost.output,
                    cacheRead: cost.cacheRead,
                    cacheWrite5m: cost.cacheWrite,
                    cacheWrite1h: nil
                ), !baseRates.isZeroPriced else {
                    continue
                }

                let (thresholdTokens, aboveRates) = extractModelsDevAboveThreshold(cost: cost)
                let contextWindow = modelPayload.limit?.context.flatMap { $0 > 0 ? $0 : nil }

                let storageKey: String = {
                    if lowerKey.hasSuffix("@default") {
                        let stripped = String(lowerKey.dropLast("@default".count))
                        return stripped.isEmpty ? lowerKey : stripped
                    }
                    return lowerKey
                }()

                let entry = ModelPricingEntry(
                    providerID: providerID,
                    modelID: storageKey,
                    displayName: modelPayload.name,
                    baseRates: baseRates,
                    contextThresholdTokens: thresholdTokens,
                    aboveThreshold: aboveRates,
                    contextWindowTokens: contextWindow,
                    effectiveDateSchedules: [],
                    sourceTier: .modelsDev
                )

                // Exact non-@default keys win over `@default`-derived keys.
                if !lowerKey.hasSuffix("@default") || providerBucket[storageKey] == nil {
                    providerBucket[storageKey] = entry
                }
            }

            if !providerBucket.isEmpty {
                entriesByProvider[providerID] = providerBucket
            }
        }

        return PricingCatalog(
            schemaVersion: currentSchemaVersion,
            generatedAt: generatedAt,
            primarySource: .modelsDev,
            entriesByProvider: entriesByProvider
        )
    }

    // MARK: - LiteLLM Whitelisted Parser

    /// Decodes `LiteLLM` `model_prices_and_context_window.json` filtering strictly to whitelisted
    /// first-party `litellm_provider`s, rejecting regional markup and `$0` subscription keys,
    /// stripping `gemini/` & `vertex_ai/` prefixes, and converting per-token USD to exact per-1M `Decimal`.
    public static func parseLiteLLMJSON(
        _ data: Data,
        generatedAt: Date = Date()
    ) throws -> PricingCatalog {
        guard !data.isEmpty else {
            throw PricingCatalogParseError.emptyPayload
        }

        let decoded: [String: LiteLLMRawEntry]
        do {
            decoded = try JSONDecoder().decode([String: LiteLLMRawEntry].self, from: data)
        } catch {
            throw PricingCatalogParseError.invalidJSON
        }

        let perMillion = Decimal(1_000_000)
        var entriesByProvider: [String: [String: ModelPricingEntry]] = [:]
        // Track keys inserted as canonical date-stripped aliases so exact undated keys always win.
        var aliasInsertedKeys: Set<String> = []

        for (rawKey, payload) in decoded {
            let trimmedKey = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
            let lowerKey = trimmedKey.lowercased()
            guard !lowerKey.isEmpty,
                  lowerKey != "sample_spec",
                  !ModelIDNormalizer.isSubscriptionOrFreeKey(lowerKey),
                  !ModelIDNormalizer.hasRegionalMarkupPrefix(lowerKey),
                  let rawProvider = payload.litellmProvider?.lowercased(),
                  let canonicalProvider = mapLiteLLMProvider(rawProvider) else {
                continue
            }

            // Reject global.* cross-region keys in LiteLLM as well.
            if lowerKey.hasPrefix("global.") {
                continue
            }

            guard let baseRates = buildScaledRates(
                input: payload.inputCostPerToken,
                output: payload.outputCostPerToken,
                cacheRead: payload.cacheReadInputTokenCost,
                cacheWrite5m: payload.cacheCreationInputTokenCost,
                cacheWrite1h: payload.cacheCreationInputTokenCostAbove1hr,
                scale: perMillion
            ), !baseRates.isZeroPriced else {
                continue
            }

            let (thresholdTokens, aboveRates) = extractLiteLLMAboveThreshold(
                payload: payload,
                scale: perMillion
            )

            let normalizedModelKey = normalizeLiteLLMKey(lowerKey)
            guard !normalizedModelKey.isEmpty,
                  !ModelIDNormalizer.denylist.contains(normalizedModelKey) else {
                continue
            }

            let contextWindow = payload.maxInputTokens.flatMap { $0 > 0 ? $0 : nil }

            let entry = ModelPricingEntry(
                providerID: canonicalProvider,
                modelID: normalizedModelKey,
                displayName: nil,
                baseRates: baseRates,
                contextThresholdTokens: thresholdTokens,
                aboveThreshold: aboveRates,
                contextWindowTokens: contextWindow,
                effectiveDateSchedules: [],
                sourceTier: .liteLLM
            )

            var providerBucket = entriesByProvider[canonicalProvider] ?? [:]
            let compoundExactID = "\(canonicalProvider)|\(normalizedModelKey)"

            // Exact keys overwrite alias-derived keys, never the other way around.
            if providerBucket[normalizedModelKey] == nil || aliasInsertedKeys.contains(compoundExactID) {
                providerBucket[normalizedModelKey] = entry
                aliasInsertedKeys.remove(compoundExactID)
            }

            // Also index date-stripped canonical family (e.g. `claude-sonnet-4-5-20250929` -> `claude-sonnet-4-5`)
            // when no exact undated key exists yet.
            let family = ModelIDNormalizer.normalize(normalizedModelKey)
            if !family.isDenylisted,
               family.canonicalFamilyID != normalizedModelKey,
               providerBucket[family.canonicalFamilyID] == nil {
                // Only promote pure dated variants (avoid letting `-cyber-permissive` overwrite base).
                if normalizedModelKey.hasPrefix(family.canonicalFamilyID + "-20") {
                    providerBucket[family.canonicalFamilyID] = ModelPricingEntry(
                        providerID: canonicalProvider,
                        modelID: family.canonicalFamilyID,
                        displayName: family.canonicalDisplayName,
                        baseRates: baseRates,
                        contextThresholdTokens: thresholdTokens,
                        aboveThreshold: aboveRates,
                        contextWindowTokens: contextWindow,
                        effectiveDateSchedules: [],
                        sourceTier: .liteLLM
                    )
                    aliasInsertedKeys.insert("\(canonicalProvider)|\(family.canonicalFamilyID)")
                }
            }

            entriesByProvider[canonicalProvider] = providerBucket
        }

        return PricingCatalog(
            schemaVersion: currentSchemaVersion,
            generatedAt: generatedAt,
            primarySource: .liteLLM,
            entriesByProvider: entriesByProvider
        )
    }

    // MARK: - Private Helpers

    private func countValidPricedModels(in providers: [String]) -> Int {
        var count = 0
        for provider in providers {
            guard let models = entriesByProvider[provider] else { continue }
            for entry in models.values where entry.baseRates.isValid && !entry.baseRates.isZeroPriced {
                count += 1
            }
        }
        return count
    }

    private static func mapLiteLLMProvider(_ rawProvider: String) -> String? {
        switch rawProvider {
        case "anthropic":
            return "anthropic"
        case "gemini":
            return "google"
        case "vertex_ai", "vertex_ai-language-models":
            return "google-vertex"
        case "vertex_ai-anthropic_models":
            return "google-vertex-anthropic"
        case "openai":
            return "openai"
        default:
            return nil
        }
    }

    private static func normalizeLiteLLMKey(_ lowerKey: String) -> String {
        if lowerKey.hasPrefix("gemini/") {
            return String(lowerKey.dropFirst("gemini/".count))
        }
        if lowerKey.hasPrefix("vertex_ai/") {
            // Preserves `openai/gpt-oss-120b-maas` from `vertex_ai/openai/gpt-oss-120b-maas`.
            return String(lowerKey.dropFirst("vertex_ai/".count))
        }
        if lowerKey.hasPrefix("anthropic/") {
            return String(lowerKey.dropFirst("anthropic/".count))
        }
        if lowerKey.hasPrefix("openai/") {
            // Preserve `openai/gpt-oss-120b-maas`; strip `openai/` for standard OpenAI keys.
            if lowerKey == "openai/gpt-oss-120b-maas" {
                return lowerKey
            }
            return String(lowerKey.dropFirst("openai/".count))
        }
        return lowerKey
    }

    private static func buildRates(
        input: JSONDecimalValue?,
        output: JSONDecimalValue?,
        cacheRead: JSONDecimalValue?,
        cacheWrite5m: JSONDecimalValue?,
        cacheWrite1h: JSONDecimalValue?
    ) -> ModelPricingTierRates? {
        guard let inVal = extractValidNonNegative(input),
              let outVal = extractValidNonNegative(output) else {
            return nil
        }
        guard let crVal = extractOptionalValidNonNegative(cacheRead),
              let cw5Val = extractOptionalValidNonNegative(cacheWrite5m),
              let cw1hVal = extractOptionalValidNonNegative(cacheWrite1h) else {
            return nil
        }
        let rates = ModelPricingTierRates(
            inputPerMillion: inVal,
            outputPerMillion: outVal,
            cacheReadPerMillion: crVal,
            cacheWrite5mPerMillion: cw5Val,
            cacheWrite1hPerMillion: cw1hVal
        )
        return rates.isValid ? rates : nil
    }

    private static func buildScaledRates(
        input: JSONDecimalValue?,
        output: JSONDecimalValue?,
        cacheRead: JSONDecimalValue?,
        cacheWrite5m: JSONDecimalValue?,
        cacheWrite1h: JSONDecimalValue?,
        scale: Decimal
    ) -> ModelPricingTierRates? {
        guard let inVal = extractValidNonNegative(input),
              let outVal = extractValidNonNegative(output) else {
            return nil
        }
        guard let crVal = extractOptionalValidNonNegative(cacheRead),
              let cw5Val = extractOptionalValidNonNegative(cacheWrite5m),
              let cw1hVal = extractOptionalValidNonNegative(cacheWrite1h) else {
            return nil
        }
        let rates = ModelPricingTierRates(
            inputPerMillion: inVal * scale,
            outputPerMillion: outVal * scale,
            cacheReadPerMillion: crVal.map { $0 * scale },
            cacheWrite5mPerMillion: cw5Val.map { $0 * scale },
            cacheWrite1hPerMillion: cw1hVal.map { $0 * scale }
        )
        return rates.isValid ? rates : nil
    }

    private static func extractValidNonNegative(_ value: JSONDecimalValue?) -> Decimal? {
        guard let value else { return nil }
        switch value {
        case .decimal(let d):
            return (!d.isNaN && d >= 0) ? d : nil
        case .invalid:
            return nil
        }
    }

    /// Returns `.some(nil)` when absent, `.some(d)` when valid, or `nil` (reject entire entry!) when present & invalid/negative/NaN.
    private static func extractOptionalValidNonNegative(_ value: JSONDecimalValue?) -> Decimal?? {
        guard let value else { return .some(nil) }
        switch value {
        case .decimal(let d):
            guard !d.isNaN, d >= 0 else { return nil }
            return .some(d)
        case .invalid:
            return nil
        }
    }

    private static func extractModelsDevAboveThreshold(
        cost: ModelsDevCostPayload
    ) -> (Int64?, ModelPricingTierRates?) {
        // Priority 1: Structured `tiers` array (`tier.type == "context"`).
        if let tiers = cost.tiers {
            let contextTiers = tiers
                .compactMap { entry -> (Int64, ModelPricingTierRates)? in
                    guard let meta = entry.tier,
                          meta.type?.lowercased() == "context",
                          let size = meta.size, size > 0,
                          let rates = buildRates(
                              input: entry.input,
                              output: entry.output,
                              cacheRead: entry.cacheRead,
                              cacheWrite5m: entry.cacheWrite,
                              cacheWrite1h: nil
                          ) else {
                        return nil
                    }
                    return (size, rates)
                }
                .sorted { $0.0 < $1.0 }

            if let first = contextTiers.first {
                return (first.0, first.1)
            }
        }

        // Priority 2: Legacy `context_over_200k` object.
        if let over200k = cost.contextOver200k,
           let rates = buildRates(
               input: over200k.input,
               output: over200k.output,
               cacheRead: over200k.cacheRead,
               cacheWrite5m: over200k.cacheWrite,
               cacheWrite1h: nil
           ) {
            return (200_000, rates)
        }

        return (nil, nil)
    }

    private static func extractLiteLLMAboveThreshold(
        payload: LiteLLMRawEntry,
        scale: Decimal
    ) -> (Int64?, ModelPricingTierRates?) {
        if let rates = buildScaledRates(
            input: payload.inputCostPerTokenAbove200k,
            output: payload.outputCostPerTokenAbove200k,
            cacheRead: payload.cacheReadInputTokenCostAbove200k,
            cacheWrite5m: payload.cacheCreationInputTokenCostAbove200k,
            cacheWrite1h: payload.cacheCreationInputTokenCostAbove1hrAbove200k,
            scale: scale
        ) {
            return (200_000, rates)
        }
        if let rates = buildScaledRates(
            input: payload.inputCostPerTokenAbove100k,
            output: payload.outputCostPerTokenAbove100k,
            cacheRead: payload.cacheReadInputTokenCostAbove100k,
            cacheWrite5m: payload.cacheCreationInputTokenCostAbove100k,
            cacheWrite1h: payload.cacheCreationInputTokenCostAbove1hrAbove100k,
            scale: scale
        ) {
            return (100_000, rates)
        }
        if let rates = buildScaledRates(
            input: payload.inputCostPerTokenAbove272k,
            output: payload.outputCostPerTokenAbove272k,
            cacheRead: payload.cacheReadInputTokenCostAbove272k,
            cacheWrite5m: payload.cacheCreationInputTokenCostAbove272k,
            cacheWrite1h: nil,
            scale: scale
        ) {
            return (272_000, rates)
        }
        return (nil, nil)
    }
}

// MARK: - Private Selective JSON Decoders (Zero Double Conversion)

private enum JSONDecimalValue: Decodable {
    case decimal(Decimal)
    case invalid

    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .invalid
            return
        }
        // Native Foundation Decimal decoding parses JSON numeric tokens directly without Double conversion.
        if let dec = try? container.decode(Decimal.self) {
            self = dec.isNaN ? .invalid : .decimal(dec)
            return
        }
        if let str = try? container.decode(String.self) {
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            if let dec = Decimal(string: trimmed, locale: Locale(identifier: "en_US_POSIX")), !dec.isNaN {
                self = .decimal(dec)
                return
            }
        }
        self = .invalid
    }
}

/// Selective top-level decoder for `models.dev/api.json`.
/// Only the 5 static `AllowedProviderKey` cases are decoded; all ~319 other providers are skipped by JSONDecoder.
private struct ModelsDevRootPayload: Decodable {
    enum AllowedProviderKey: String, CodingKey, CaseIterable {
        case anthropic = "anthropic"
        case google = "google"
        case googleVertex = "google-vertex"
        case googleVertexAnthropic = "google-vertex-anthropic"
        case openai = "openai"
    }

    let providers: [String: ModelsDevProviderPayload]

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: AllowedProviderKey.self)
        var result: [String: ModelsDevProviderPayload] = [:]
        for key in AllowedProviderKey.allCases {
            if let payload = try container.decodeIfPresent(ModelsDevProviderPayload.self, forKey: key) {
                result[key.rawValue] = payload
            }
        }
        self.providers = result
    }
}

private struct ModelsDevProviderPayload: Decodable {
    let models: [String: ModelsDevModelPayload]?
}

private struct ModelsDevModelPayload: Decodable {
    let name: String?
    let cost: ModelsDevCostPayload?
    let limit: ModelsDevLimitPayload?

    private enum CodingKeys: String, CodingKey {
        case name, cost, limit
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.name = try? container.decodeIfPresent(String.self, forKey: .name)
        self.cost = try? container.decodeIfPresent(ModelsDevCostPayload.self, forKey: .cost)
        self.limit = try? container.decodeIfPresent(ModelsDevLimitPayload.self, forKey: .limit)
    }
}

private struct ModelsDevLimitPayload: Decodable {
    let context: Int64?
}

private struct ModelsDevCostPayload: Decodable {
    let input: JSONDecimalValue?
    let output: JSONDecimalValue?
    let cacheRead: JSONDecimalValue?
    let cacheWrite: JSONDecimalValue?
    let contextOver200k: ModelsDevRatesSubset?
    let tiers: [ModelsDevTierEntry]?

    private enum CodingKeys: String, CodingKey {
        case input
        case output
        case cacheRead = "cache_read"
        case cacheWrite = "cache_write"
        case contextOver200k = "context_over_200k"
        case tiers
    }
}

private struct ModelsDevRatesSubset: Decodable {
    let input: JSONDecimalValue?
    let output: JSONDecimalValue?
    let cacheRead: JSONDecimalValue?
    let cacheWrite: JSONDecimalValue?

    private enum CodingKeys: String, CodingKey {
        case input
        case output
        case cacheRead = "cache_read"
        case cacheWrite = "cache_write"
    }
}

private struct ModelsDevTierEntry: Decodable {
    let tier: ModelsDevTierMetadata?
    let input: JSONDecimalValue?
    let output: JSONDecimalValue?
    let cacheRead: JSONDecimalValue?
    let cacheWrite: JSONDecimalValue?

    private enum CodingKeys: String, CodingKey {
        case tier
        case input
        case output
        case cacheRead = "cache_read"
        case cacheWrite = "cache_write"
    }
}

private struct ModelsDevTierMetadata: Decodable {
    let type: String?
    let size: Int64?
}

private struct LiteLLMRawEntry: Decodable {
    let litellmProvider: String?
    let maxInputTokens: Int64?
    let inputCostPerToken: JSONDecimalValue?
    let outputCostPerToken: JSONDecimalValue?
    let cacheReadInputTokenCost: JSONDecimalValue?
    let cacheCreationInputTokenCost: JSONDecimalValue?
    let cacheCreationInputTokenCostAbove1hr: JSONDecimalValue?

    let inputCostPerTokenAbove200k: JSONDecimalValue?
    let outputCostPerTokenAbove200k: JSONDecimalValue?
    let cacheReadInputTokenCostAbove200k: JSONDecimalValue?
    let cacheCreationInputTokenCostAbove200k: JSONDecimalValue?
    let cacheCreationInputTokenCostAbove1hrAbove200k: JSONDecimalValue?

    let inputCostPerTokenAbove100k: JSONDecimalValue?
    let outputCostPerTokenAbove100k: JSONDecimalValue?
    let cacheReadInputTokenCostAbove100k: JSONDecimalValue?
    let cacheCreationInputTokenCostAbove100k: JSONDecimalValue?
    let cacheCreationInputTokenCostAbove1hrAbove100k: JSONDecimalValue?

    let inputCostPerTokenAbove272k: JSONDecimalValue?
    let outputCostPerTokenAbove272k: JSONDecimalValue?
    let cacheReadInputTokenCostAbove272k: JSONDecimalValue?
    let cacheCreationInputTokenCostAbove272k: JSONDecimalValue?

    private enum CodingKeys: String, CodingKey {
        case litellmProvider = "litellm_provider"
        case maxInputTokens = "max_input_tokens"
        case inputCostPerToken = "input_cost_per_token"
        case outputCostPerToken = "output_cost_per_token"
        case cacheReadInputTokenCost = "cache_read_input_token_cost"
        case cacheCreationInputTokenCost = "cache_creation_input_token_cost"
        case cacheCreationInputTokenCostAbove1hr = "cache_creation_input_token_cost_above_1hr"
        case inputCostPerTokenAbove200k = "input_cost_per_token_above_200k_tokens"
        case outputCostPerTokenAbove200k = "output_cost_per_token_above_200k_tokens"
        case cacheReadInputTokenCostAbove200k = "cache_read_input_token_cost_above_200k_tokens"
        case cacheCreationInputTokenCostAbove200k = "cache_creation_input_token_cost_above_200k_tokens"
        case cacheCreationInputTokenCostAbove1hrAbove200k = "cache_creation_input_token_cost_above_1hr_above_200k_tokens"
        case inputCostPerTokenAbove100k = "input_cost_per_token_above_100k_tokens"
        case outputCostPerTokenAbove100k = "output_cost_per_token_above_100k_tokens"
        case cacheReadInputTokenCostAbove100k = "cache_read_input_token_cost_above_100k_tokens"
        case cacheCreationInputTokenCostAbove100k = "cache_creation_input_token_cost_above_100k_tokens"
        case cacheCreationInputTokenCostAbove1hrAbove100k = "cache_creation_input_token_cost_above_1hr_above_100k_tokens"
        case inputCostPerTokenAbove272k = "input_cost_per_token_above_272k_tokens"
        case outputCostPerTokenAbove272k = "output_cost_per_token_above_272k_tokens"
        case cacheReadInputTokenCostAbove272k = "cache_read_input_token_cost_above_272k_tokens"
        case cacheCreationInputTokenCostAbove272k = "cache_creation_input_token_cost_above_272k_tokens"
    }

    init(from decoder: any Decoder) throws {
        // Tolerate non-object top-level values (if any) cleanly without aborting the entire catalog.
        guard let container = try? decoder.container(keyedBy: CodingKeys.self) else {
            self.litellmProvider = nil
            self.maxInputTokens = nil
            self.inputCostPerToken = nil
            self.outputCostPerToken = nil
            self.cacheReadInputTokenCost = nil
            self.cacheCreationInputTokenCost = nil
            self.cacheCreationInputTokenCostAbove1hr = nil
            self.inputCostPerTokenAbove200k = nil
            self.outputCostPerTokenAbove200k = nil
            self.cacheReadInputTokenCostAbove200k = nil
            self.cacheCreationInputTokenCostAbove200k = nil
            self.cacheCreationInputTokenCostAbove1hrAbove200k = nil
            self.inputCostPerTokenAbove100k = nil
            self.outputCostPerTokenAbove100k = nil
            self.cacheReadInputTokenCostAbove100k = nil
            self.cacheCreationInputTokenCostAbove100k = nil
            self.cacheCreationInputTokenCostAbove1hrAbove100k = nil
            self.inputCostPerTokenAbove272k = nil
            self.outputCostPerTokenAbove272k = nil
            self.cacheReadInputTokenCostAbove272k = nil
            self.cacheCreationInputTokenCostAbove272k = nil
            return
        }

        self.litellmProvider = try? container.decodeIfPresent(String.self, forKey: .litellmProvider)
        self.maxInputTokens = try? container.decodeIfPresent(Int64.self, forKey: .maxInputTokens)
        self.inputCostPerToken = try? container.decodeIfPresent(JSONDecimalValue.self, forKey: .inputCostPerToken)
        self.outputCostPerToken = try? container.decodeIfPresent(JSONDecimalValue.self, forKey: .outputCostPerToken)
        self.cacheReadInputTokenCost = try? container.decodeIfPresent(JSONDecimalValue.self, forKey: .cacheReadInputTokenCost)
        self.cacheCreationInputTokenCost = try? container.decodeIfPresent(JSONDecimalValue.self, forKey: .cacheCreationInputTokenCost)
        self.cacheCreationInputTokenCostAbove1hr = try? container.decodeIfPresent(JSONDecimalValue.self, forKey: .cacheCreationInputTokenCostAbove1hr)

        self.inputCostPerTokenAbove200k = try? container.decodeIfPresent(JSONDecimalValue.self, forKey: .inputCostPerTokenAbove200k)
        self.outputCostPerTokenAbove200k = try? container.decodeIfPresent(JSONDecimalValue.self, forKey: .outputCostPerTokenAbove200k)
        self.cacheReadInputTokenCostAbove200k = try? container.decodeIfPresent(JSONDecimalValue.self, forKey: .cacheReadInputTokenCostAbove200k)
        self.cacheCreationInputTokenCostAbove200k = try? container.decodeIfPresent(JSONDecimalValue.self, forKey: .cacheCreationInputTokenCostAbove200k)
        self.cacheCreationInputTokenCostAbove1hrAbove200k = try? container.decodeIfPresent(JSONDecimalValue.self, forKey: .cacheCreationInputTokenCostAbove1hrAbove200k)

        self.inputCostPerTokenAbove100k = try? container.decodeIfPresent(JSONDecimalValue.self, forKey: .inputCostPerTokenAbove100k)
        self.outputCostPerTokenAbove100k = try? container.decodeIfPresent(JSONDecimalValue.self, forKey: .outputCostPerTokenAbove100k)
        self.cacheReadInputTokenCostAbove100k = try? container.decodeIfPresent(JSONDecimalValue.self, forKey: .cacheReadInputTokenCostAbove100k)
        self.cacheCreationInputTokenCostAbove100k = try? container.decodeIfPresent(JSONDecimalValue.self, forKey: .cacheCreationInputTokenCostAbove100k)
        self.cacheCreationInputTokenCostAbove1hrAbove100k = try? container.decodeIfPresent(JSONDecimalValue.self, forKey: .cacheCreationInputTokenCostAbove1hrAbove100k)

        self.inputCostPerTokenAbove272k = try? container.decodeIfPresent(JSONDecimalValue.self, forKey: .inputCostPerTokenAbove272k)
        self.outputCostPerTokenAbove272k = try? container.decodeIfPresent(JSONDecimalValue.self, forKey: .outputCostPerTokenAbove272k)
        self.cacheReadInputTokenCostAbove272k = try? container.decodeIfPresent(JSONDecimalValue.self, forKey: .cacheReadInputTokenCostAbove272k)
        self.cacheCreationInputTokenCostAbove272k = try? container.decodeIfPresent(JSONDecimalValue.self, forKey: .cacheCreationInputTokenCostAbove272k)
    }
}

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
        countValidPricedModels(in: ["anthropic", "google-vertex-anthropic"]) >= 1
            && countValidPricedModels(in: ["google", "google-vertex"]) >= 1
    }

    /// Merges fallback entries (e.g. previous cached catalog or `BundledPricingSnapshot.defaultCatalog`)
    /// so retired/omitted models (such as `claude-sonnet-4-5`) and historical `effectiveDateSchedules`
    /// never vanish after an upstream refresh.
    public func mergingFallbackPricing(from fallback: PricingCatalog) -> PricingCatalog {
        var merged = entriesByProvider

        for (providerID, fallbackModels) in fallback.entriesByProvider {
            var providerBucket = merged[providerID] ?? [:]

            for (modelKey, fallbackEntry) in fallbackModels {
                guard let existing = providerBucket[modelKey] else {
                    providerBucket[modelKey] = fallbackEntry
                    continue
                }

                let mergedSchedules: [EffectiveDateRateSchedule]
                if !existing.effectiveDateSchedules.isEmpty { mergedSchedules = existing.effectiveDateSchedules }
                else if existing.sourceTier == .bundled { mergedSchedules = fallbackEntry.effectiveDateSchedules }
                else {
                    // Carry over ONLY already-occurred historical windows (`effectiveUntil != nil && effectiveUntil <= generatedAt`)
                    // so future bundled schedules never hijack live remote pricing catalogs.
                    mergedSchedules = fallbackEntry.effectiveDateSchedules.filter { ($0.effectiveUntil ?? .distantFuture) <= generatedAt }
                }

                let mergedDisplayName = existing.displayName ?? fallbackEntry.displayName
                var mergedBaseRates = existing.baseRates
                if existing.baseRates.cacheWrite1hPerMillion == nil,
                   let fallback1h = fallbackEntry.baseRates.cacheWrite1hPerMillion,
                   existing.baseRates.inputPerMillion == fallbackEntry.baseRates.inputPerMillion,
                   existing.baseRates.cacheWrite5mPerMillion == fallbackEntry.baseRates.cacheWrite5mPerMillion {
                    mergedBaseRates = ModelPricingTierRates(
                        inputPerMillion: existing.baseRates.inputPerMillion, outputPerMillion: existing.baseRates.outputPerMillion,
                        cacheReadPerMillion: existing.baseRates.cacheReadPerMillion,
                        cacheWrite5mPerMillion: existing.baseRates.cacheWrite5mPerMillion, cacheWrite1hPerMillion: fallback1h
                    )
                }

                if mergedSchedules != existing.effectiveDateSchedules || mergedDisplayName != existing.displayName || mergedBaseRates != existing.baseRates {
                    providerBucket[modelKey] = ModelPricingEntry(
                        providerID: existing.providerID, modelID: existing.modelID, displayName: mergedDisplayName,
                        baseRates: mergedBaseRates, contextThresholdTokens: existing.contextThresholdTokens,
                        aboveThreshold: existing.aboveThreshold, contextWindowTokens: existing.contextWindowTokens ?? fallbackEntry.contextWindowTokens,
                        effectiveDateSchedules: mergedSchedules, sourceTier: existing.sourceTier
                    )
                }
            }
            merged[providerID] = providerBucket
        }
        return PricingCatalog(schemaVersion: schemaVersion, generatedAt: generatedAt, primarySource: primarySource, entriesByProvider: merged)
    }

    /// Pre-resolved effective per-1M token rates for a single pricing tier (base or above-threshold),
    /// with proportional cache fallbacks and `1.6x` 1h cache write fallbacks computed once per model.
    internal struct EffectiveTierRates: Sendable {
        let inputRate, outputRate, cacheReadRate, cacheWrite5mRate, cacheWrite1hRate: Decimal

        static func base(from base: ModelPricingTierRates) -> EffectiveTierRates {
            let cw5 = base.cacheWrite5mPerMillion ?? 0
            let cw1h = base.cacheWrite1hPerMillion ?? (cw5 > 0 ? cw5 * UsageAggregator.cacheWrite1hFallbackMultiplier : 0)
            return EffectiveTierRates(
                inputRate: base.inputPerMillion, outputRate: base.outputPerMillion,
                cacheReadRate: base.cacheReadPerMillion ?? 0, cacheWrite5mRate: cw5, cacheWrite1hRate: cw1h
            )
        }

        static func aboveThreshold(base: ModelPricingTierRates, above: ModelPricingTierRates) -> EffectiveTierRates {
            let ratio: Decimal? = base.inputPerMillion > 0 ? (above.inputPerMillion / base.inputPerMillion) : nil
            func scale(_ aboveVal: Decimal?, _ baseVal: Decimal?) -> Decimal {
                aboveVal ?? baseVal.map { b in ratio.map { r in b * r } ?? b } ?? 0
            }
            let cw5 = scale(above.cacheWrite5mPerMillion, base.cacheWrite5mPerMillion)
            let cw1h = above.cacheWrite1hPerMillion
                ?? (cw5 > 0 ? cw5 * UsageAggregator.cacheWrite1hFallbackMultiplier : scale(nil, base.cacheWrite1hPerMillion))
            return EffectiveTierRates(
                inputRate: above.inputPerMillion, outputRate: above.outputPerMillion,
                cacheReadRate: scale(above.cacheReadPerMillion, base.cacheReadPerMillion),
                cacheWrite5mRate: cw5, cacheWrite1hRate: cw1h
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
            for key in [canonicalKey, "\(canonicalKey)@default"] {
                if let candidate = models[key], candidate.baseRates.isValid, !candidate.baseRates.isZeroPriced {
                    matchedEntry = candidate
                    break
                }
            }
            if matchedEntry != nil { break }
        }
        guard let entry = matchedEntry else { return nil }

        let rawSchedules = entry.effectiveDateSchedules.isEmpty
            ? (fallbackSchedules[canonicalKey] ?? [])
            : entry.effectiveDateSchedules
        let resolvedDisplayName = entry.displayName ?? normalized.canonicalDisplayName
        func makeResolved(
            _ rates: ModelPricingTierRates, _ threshold: Int64?, _ above: ModelPricingTierRates?, _ tier: PricingSourceTier
        ) -> PreparedPricingOutcome {
            PreparedPricingOutcome(resolved: ResolvedModelPricing(
                canonicalFamilyID: canonicalKey, matchedProviderID: entry.providerID, matchedModelID: entry.modelID,
                displayName: resolvedDisplayName, baseRates: rates,
                contextThresholdTokens: threshold, aboveThreshold: above, provenance: .priced(tier)
            ))
        }

        let preparedSchedules: [PreparedScheduleEntry] = rawSchedules.compactMap { schedule in
            if schedule.effectiveUntil == nil {
                guard entry.sourceTier == .bundled else { return nil }
            } else if entry.sourceTier != .bundled, let until = schedule.effectiveUntil, until > generatedAt {
                return nil
            }
            guard schedule.baseRates.isValid else { return nil }
            return PreparedScheduleEntry(schedule: schedule, outcome: makeResolved(
                schedule.baseRates, schedule.contextThresholdTokens ?? entry.contextThresholdTokens,
                schedule.aboveThreshold ?? entry.aboveThreshold, .rateSchedule
            ))
        }

        return PreparedModelPricing(
            canonicalKey: canonicalKey, entry: entry, displayName: resolvedDisplayName,
            preparedSchedules: preparedSchedules,
            defaultOutcome: makeResolved(entry.baseRates, entry.contextThresholdTokens, entry.aboveThreshold, entry.sourceTier)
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
        let decoded: ModelsDevRootPayload = try decodeCatalogPayload(data)
        var entriesByProvider: [String: [String: ModelPricingEntry]] = [:]

        for (providerID, providerPayload) in decoded.providers {
            guard let models = providerPayload.models else { continue }
            var providerBucket: [String: ModelPricingEntry] = [:]

            for (rawModelKey, modelPayload) in models {
                let lowerKey = rawModelKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard !lowerKey.isEmpty,
                      !ModelIDNormalizer.isSubscriptionOrFreeKey(lowerKey),
                      !ModelIDNormalizer.hasRegionalMarkupPrefix(lowerKey),
                      let cost = modelPayload.cost,
                      let baseRates = buildRates(
                          input: cost.input, output: cost.output,
                          cacheRead: cost.cacheRead, cacheWrite5m: cost.cacheWrite, cacheWrite1h: nil
                      ),
                      !baseRates.isZeroPriced else {
                    continue
                }

                let (thresholdTokens, aboveRates) = extractModelsDevAboveThreshold(cost: cost)
                let contextWindow = modelPayload.limit?.context.flatMap { $0 > 0 ? $0 : nil }
                let storageKey = lowerKey.hasSuffix("@default") && lowerKey.count > 8 ? String(lowerKey.dropLast(8)) : lowerKey

                // Exact non-@default keys win over `@default`-derived keys.
                if !lowerKey.hasSuffix("@default") || providerBucket[storageKey] == nil {
                    providerBucket[storageKey] = ModelPricingEntry(
                        providerID: providerID, modelID: storageKey, displayName: modelPayload.name,
                        baseRates: baseRates, contextThresholdTokens: thresholdTokens, aboveThreshold: aboveRates,
                        contextWindowTokens: contextWindow, effectiveDateSchedules: [], sourceTier: .modelsDev
                    )
                }
            }
            if !providerBucket.isEmpty { entriesByProvider[providerID] = providerBucket }
        }
        return PricingCatalog(schemaVersion: currentSchemaVersion, generatedAt: generatedAt, primarySource: .modelsDev, entriesByProvider: entriesByProvider)
    }

    // MARK: - LiteLLM Whitelisted Parser

    /// Decodes `LiteLLM` `model_prices_and_context_window.json` filtering strictly to whitelisted
    /// first-party `litellm_provider`s, rejecting regional markup and `$0` subscription keys,
    /// stripping `gemini/` & `vertex_ai/` prefixes, and converting per-token USD to exact per-1M `Decimal`.
    public static func parseLiteLLMJSON(_ data: Data, generatedAt: Date = Date()) throws -> PricingCatalog {
        let decoded: [String: LiteLLMRawEntry] = try decodeCatalogPayload(data)
        let perMillion = Decimal(1_000_000)
        var entriesByProvider: [String: [String: ModelPricingEntry]] = [:]
        // Track keys inserted as canonical date-stripped aliases so exact undated keys always win.
        var aliasInsertedKeys: Set<String> = []

        for (rawKey, payload) in decoded {
            let lowerKey = rawKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !lowerKey.isEmpty, lowerKey != "sample_spec", !lowerKey.hasPrefix("global."),
                  !ModelIDNormalizer.isSubscriptionOrFreeKey(lowerKey),
                  !ModelIDNormalizer.hasRegionalMarkupPrefix(lowerKey),
                  let rawProvider = payload.litellmProvider?.lowercased(),
                  let canonicalProvider = liteLLMProviderMap[rawProvider],
                  let baseRates = buildRates(payload.baseFields, scale: perMillion),
                  !baseRates.isZeroPriced else { continue }

            let normalizedModelKey = normalizeLiteLLMKey(lowerKey)
            guard !normalizedModelKey.isEmpty, !ModelIDNormalizer.denylist.contains(normalizedModelKey) else { continue }

            let aboveTuple = payload.thresholdFields.lazy.compactMap { threshold, fields in
                buildRates(fields, scale: perMillion).map { (threshold, $0) }
            }.first
            let contextWindow = payload.maxInputTokens.flatMap { $0 > 0 ? $0 : nil }
            func makeEntry(_ modelID: String, _ displayName: String?) -> ModelPricingEntry {
                ModelPricingEntry(
                    providerID: canonicalProvider, modelID: modelID, displayName: displayName,
                    baseRates: baseRates, contextThresholdTokens: aboveTuple?.0, aboveThreshold: aboveTuple?.1,
                    contextWindowTokens: contextWindow, effectiveDateSchedules: [], sourceTier: .liteLLM
                )
            }

            var providerBucket = entriesByProvider[canonicalProvider] ?? [:]
            let compoundExactID = "\(canonicalProvider)|\(normalizedModelKey)"
            // Exact keys overwrite alias-derived keys, never the other way around.
            if providerBucket[normalizedModelKey] == nil || aliasInsertedKeys.contains(compoundExactID) {
                providerBucket[normalizedModelKey] = makeEntry(normalizedModelKey, nil)
                aliasInsertedKeys.remove(compoundExactID)
            }

            // Index date-stripped canonical family (`claude-sonnet-4-5-20250929` -> `claude-sonnet-4-5`) when undated is absent.
            let family = ModelIDNormalizer.normalize(normalizedModelKey)
            if !family.isDenylisted, family.canonicalFamilyID != normalizedModelKey,
               providerBucket[family.canonicalFamilyID] == nil,
               normalizedModelKey.hasPrefix(family.canonicalFamilyID + "-20") {
                providerBucket[family.canonicalFamilyID] = makeEntry(family.canonicalFamilyID, family.canonicalDisplayName)
                aliasInsertedKeys.insert("\(canonicalProvider)|\(family.canonicalFamilyID)")
            }

            entriesByProvider[canonicalProvider] = providerBucket
        }

        return PricingCatalog(schemaVersion: currentSchemaVersion, generatedAt: generatedAt, primarySource: .liteLLM, entriesByProvider: entriesByProvider)
    }

    // MARK: - Private Helpers

    private static let liteLLMProviderMap: [String: String] = [
        "anthropic": "anthropic",
        "gemini": "google",
        "vertex_ai": "google-vertex",
        "vertex_ai-language-models": "google-vertex",
        "vertex_ai-anthropic_models": "google-vertex-anthropic",
        "openai": "openai"
    ]

    private static func decodeCatalogPayload<T: Decodable>(_ data: Data) throws -> T {
        guard !data.isEmpty else { throw PricingCatalogParseError.emptyPayload }
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw PricingCatalogParseError.invalidJSON
        }
    }

    private func countValidPricedModels(in providers: [String]) -> Int {
        providers.reduce(into: 0) { count, provider in
            guard let models = entriesByProvider[provider] else { return }
            count += models.values.count(where: { $0.baseRates.isValid && !$0.baseRates.isZeroPriced })
        }
    }

    private static func normalizeLiteLLMKey(_ lowerKey: String) -> String {
        for prefix in ["gemini/", "vertex_ai/", "anthropic/"] where lowerKey.hasPrefix(prefix) {
            return String(lowerKey.dropFirst(prefix.count))
        }
        if lowerKey.hasPrefix("openai/") && lowerKey != "openai/gpt-oss-120b-maas" {
            return String(lowerKey.dropFirst("openai/".count))
        }
        return lowerKey
    }

    private static func buildRates(_ fields: LiteLLMRateFields, scale: Decimal) -> ModelPricingTierRates? {
        buildRates(
            input: fields.input, output: fields.output,
            cacheRead: fields.cacheRead, cacheWrite5m: fields.cacheWrite5m, cacheWrite1h: fields.cacheWrite1h,
            scale: scale
        )
    }

    private static func buildRates(
        input: JSONDecimalValue?,
        output: JSONDecimalValue?,
        cacheRead: JSONDecimalValue?,
        cacheWrite5m: JSONDecimalValue?,
        cacheWrite1h: JSONDecimalValue?,
        scale: Decimal = 1
    ) -> ModelPricingTierRates? {
        guard let inVal = extractValidNonNegative(input),
              let outVal = extractValidNonNegative(output),
              let crVal = extractOptionalValidNonNegative(cacheRead),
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
        guard case .decimal(let d) = value, !d.isNaN, d >= 0 else { return nil }
        return d
    }

    /// Returns `.some(nil)` when absent, `.some(d)` when valid, or `nil` (reject entire entry!) when present & invalid/negative/NaN.
    private static func extractOptionalValidNonNegative(_ value: JSONDecimalValue?) -> Decimal?? {
        guard let value else { return .some(nil) }
        guard case .decimal(let d) = value, !d.isNaN, d >= 0 else { return nil }
        return .some(d)
    }

    private static func buildRates(_ t: ModelsDevTierEntry) -> ModelPricingTierRates? {
        buildRates(input: t.input, output: t.output, cacheRead: t.cacheRead, cacheWrite5m: t.cacheWrite, cacheWrite1h: nil)
    }

    private static func extractModelsDevAboveThreshold(cost: ModelsDevCostPayload) -> (Int64?, ModelPricingTierRates?) {
        // Priority 1: Structured `tiers` array (`tier.type == "context"`).
        if let first = cost.tiers?.compactMap({ entry -> (Int64, ModelPricingTierRates)? in
            guard let meta = entry.tier, meta.type?.lowercased() == "context",
                  let size = meta.size, size > 0, let rates = buildRates(entry) else { return nil }
            return (size, rates)
        }).min(by: { $0.0 < $1.0 }) { return first }
        // Priority 2: Legacy `context_over_200k` object.
        if let over200k = cost.contextOver200k, let rates = buildRates(over200k) { return (200_000, rates) }
        return (nil, nil)
    }
}

// MARK: - Private Selective JSON Decoders (Zero Double Conversion)

private enum JSONDecimalValue: Decodable {
    case decimal(Decimal), invalid

    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .invalid; return }
        if let dec = try? container.decode(Decimal.self) { self = dec.isNaN ? .invalid : .decimal(dec); return }
        if let str = try? container.decode(String.self),
           let dec = Decimal(string: str.trimmingCharacters(in: .whitespacesAndNewlines), locale: Locale(identifier: "en_US_POSIX")),
           !dec.isNaN {
            self = .decimal(dec); return
        }
        self = .invalid
    }
}

/// Selective top-level decoder for `models.dev/api.json` (only the 5 first-party providers).
private struct ModelsDevRootPayload: Decodable {
    enum AllowedProviderKey: String, CodingKey, CaseIterable {
        case anthropic = "anthropic", google = "google", googleVertex = "google-vertex"
        case googleVertexAnthropic = "google-vertex-anthropic", openai = "openai"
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

private struct ModelsDevProviderPayload: Decodable { let models: [String: ModelsDevModelPayload]? }
private struct ModelsDevLimitPayload: Decodable { let context: Int64? }
private struct ModelsDevTierMetadata: Decodable { let type: String?; let size: Int64? }

private struct ModelsDevModelPayload: Decodable {
    let name: String?; let cost: ModelsDevCostPayload?; let limit: ModelsDevLimitPayload?
    private enum CodingKeys: String, CodingKey { case name, cost, limit }
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try? container.decodeIfPresent(String.self, forKey: .name)
        cost = try? container.decodeIfPresent(ModelsDevCostPayload.self, forKey: .cost)
        limit = try? container.decodeIfPresent(ModelsDevLimitPayload.self, forKey: .limit)
    }
}

private struct ModelsDevCostPayload: Decodable {
    let input, output, cacheRead, cacheWrite: JSONDecimalValue?
    let contextOver200k: ModelsDevTierEntry?; let tiers: [ModelsDevTierEntry]?
    private enum CodingKeys: String, CodingKey {
        case input, output, tiers, cacheRead = "cache_read", cacheWrite = "cache_write", contextOver200k = "context_over_200k"
    }
}

private struct ModelsDevTierEntry: Decodable {
    let tier: ModelsDevTierMetadata?
    let input, output, cacheRead, cacheWrite: JSONDecimalValue?
    private enum CodingKeys: String, CodingKey { case tier, input, output, cacheRead = "cache_read", cacheWrite = "cache_write" }
}

private struct LiteLLMRateFields {
    let input, output, cacheRead, cacheWrite5m, cacheWrite1h: JSONDecimalValue?
}

private struct LiteLLMRawEntry: Decodable {
    let litellmProvider: String?; let maxInputTokens: Int64?
    let baseFields: LiteLLMRateFields; let thresholdFields: [(Int64, LiteLLMRateFields)]

    private struct DynamicKey: CodingKey {
        var stringValue: String; var intValue: Int? { nil }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
        init(_ string: String) { self.stringValue = string }
    }

    init(from decoder: any Decoder) throws {
        guard let c = try? decoder.container(keyedBy: DynamicKey.self) else {
            litellmProvider = nil; maxInputTokens = nil
            baseFields = LiteLLMRateFields(input: nil, output: nil, cacheRead: nil, cacheWrite5m: nil, cacheWrite1h: nil)
            thresholdFields = []; return
        }
        func dec(_ key: String) -> JSONDecimalValue? { try? c.decodeIfPresent(JSONDecimalValue.self, forKey: DynamicKey(key)) }
        func tier(_ suffix: String, include1h: Bool) -> LiteLLMRateFields {
            LiteLLMRateFields(
                input: dec("input_cost_per_token\(suffix)"), output: dec("output_cost_per_token\(suffix)"),
                cacheRead: dec("cache_read_input_token_cost\(suffix)"), cacheWrite5m: dec("cache_creation_input_token_cost\(suffix)"),
                cacheWrite1h: include1h ? dec("cache_creation_input_token_cost_above_1hr\(suffix)") : nil
            )
        }
        litellmProvider = try? c.decodeIfPresent(String.self, forKey: DynamicKey("litellm_provider"))
        maxInputTokens = try? c.decodeIfPresent(Int64.self, forKey: DynamicKey("max_input_tokens"))
        baseFields = tier("", include1h: true)
        thresholdFields = [(200_000, "_above_200k_tokens", true), (100_000, "_above_100k_tokens", true), (272_000, "_above_272k_tokens", false)]
            .map { ($0.0, tier($0.1, include1h: $0.2)) }
    }
}

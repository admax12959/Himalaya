public import Foundation

/// Curated offline first-party pricing snapshot and effective-date historical rate schedules.
///
/// Serves both as the immediate zero-latency offline baseline (`PricingCatalogMachine.Baseline.bundledOnly`)
/// and as the fallback merge layer so models omitted from an upstream feed (e.g. `claude-sonnet-4-5`)
/// and historical pricing transitions never break billing accuracy.
public enum BundledPricingSnapshot {
    /// Snapshot reference timestamp: `2026-12-01T00:00:00Z`.
    public static let snapshotDate = Date(timeIntervalSince1970: 1_796_083_200)

    /// Effective timestamp (`2026-12-01T00:00:00Z`) when `gemini-4-argon` and `gemini-4-carbon`
    /// doubled from `$2 / $10 / $0.10` to `$4 / $20 / $0.20` per 1M tokens.
    public static let gemini4DoublingEffectiveDate = Date(timeIntervalSince1970: 1_796_083_200)

    /// Effective timestamp (`2027-01-01T00:00:00Z`) when `gemini-3.8-flash` transitions from
    /// `$0.75 / $3.75 / $0.075` to `$1.50 / $7.50 / $0.15` per 1M tokens.
    public static let gemini38FlashDoublingEffectiveDate = Date(timeIntervalSince1970: 1_798_761_600)

    /// Historical effective-date rate schedules keyed by canonical family ID.
    /// Consulted even when live remote feeds (`models.dev` / `LiteLLM`) provide the base entry
    /// so historical turns prior to `effectiveUntil` retain exact point-in-time pricing.
    /// MUST contain ONLY closed historical windows (`effectiveUntil != nil`).
    public static let historicalRateSchedules: [String: [EffectiveDateRateSchedule]] = {
        let g4Prior = EffectiveDateRateSchedule(
            effectiveFrom: nil, effectiveUntil: gemini4DoublingEffectiveDate,
            baseRates: rates("2", "10", "0.10")
        )
        return ["gemini-4-argon": [g4Prior], "gemini-4-carbon": [g4Prior]]
    }()

    /// Forward-looking bundled-only rate schedules (`effectiveUntil == nil`) for announced future
    /// price transitions. Applied EXCLUSIVELY when `entry.sourceTier == .bundled` so offline users
    /// get scheduled transitions without EVER hijacking live `models.dev` / `LiteLLM` pricing.
    public static let bundledFutureRateSchedules: [String: [EffectiveDateRateSchedule]] = [
        "gemini-3.8-flash": [
            EffectiveDateRateSchedule(
                effectiveFrom: gemini38FlashDoublingEffectiveDate, effectiveUntil: nil,
                baseRates: rates("1.50", "7.50", "0.15")
            )
        ]
    ]

    /// Curated offline first-party pricing catalog covering all current Antigravity, Gemini, Claude, and GPT models.
    public static let defaultCatalog: PricingCatalog = {
        let rows: [(provider: String, id: String, name: String, base: ModelPricingTierRates, threshold: Int64?, above: ModelPricingTierRates?, ctx: Int64, schedules: [EffectiveDateRateSchedule])] = [
            // Google
            ("google", "gemini-4-neon", "Gemini 4 Neon", rates("3", "15", "0.15"), nil, nil, 1_048_576, []),
            ("google", "gemini-4-argon", "Gemini 4 Argon", rates("4", "20", "0.20"), nil, nil, 1_048_576, historicalRateSchedules["gemini-4-argon"] ?? []),
            ("google", "gemini-4-carbon", "Gemini 4 Carbon", rates("4", "20", "0.20"), nil, nil, 1_048_576, historicalRateSchedules["gemini-4-carbon"] ?? []),
            ("google", "gemini-4-hydrogen", "Gemini 4 Hydrogen", rates("1.50", "7.50", "0.075"), nil, nil, 1_048_576, []),
            ("google", "gemini-3.8-flash", "Gemini 3.8 Flash", rates("0.75", "3.75", "0.075"), nil, nil, 1_048_576, bundledFutureRateSchedules["gemini-3.8-flash"] ?? []),
            ("google", "gemini-3.5-flash", "Gemini 3.5 Flash", rates("1.50", "9", "0.15"), nil, nil, 1_048_576, []),
            ("google", "gemini-3.5-flash-lite", "Gemini 3.5 Flash Lite", rates("0.30", "2.50", "0.03"), nil, nil, 1_048_576, []),
            ("google", "gemini-3.1-pro-preview", "Gemini 3.1 Pro", rates("2", "12", "0.20"), 200_000, rates("4", "18", "0.40"), 1_048_576, []),
            ("google", "gemini-3.1-flash-lite", "Gemini 3.1 Flash Lite", rates("0.25", "1.50", "0.025"), nil, nil, 1_048_576, []),
            ("google", "gemini-3-flash-preview", "Gemini 3 Flash", rates("0.50", "3", "0.05"), nil, nil, 1_048_576, []),
            // Google Vertex
            ("google-vertex", "openai/gpt-oss-120b-maas", "GPT-OSS 120B", rates("0.09", "0.36"), nil, nil, 131_072, []),
            // Anthropic
            ("anthropic", "claude-haiku-4-5", "Claude Haiku 4.5", rates("1", "5", "0.10", "1.25", "2"), nil, nil, 200_000, []),
            ("anthropic", "claude-sonnet-4-5", "Claude Sonnet 4.5", rates("3", "15", "0.30", "3.75", "6"), 200_000, rates("6", "22.50", "0.60", "7.50", "12"), 200_000, []),
            ("anthropic", "claude-opus-4-6", "Claude Opus 4.6", rates("5", "25", "0.50", "6.25", "10"), nil, nil, 1_000_000, []),
            ("anthropic", "claude-sonnet-4-6", "Claude Sonnet 4.6", rates("3", "15", "0.30", "3.75", "6"), nil, nil, 1_000_000, []),
            ("anthropic", "claude-opus-5", "Claude Opus 5", rates("5", "25", "0.50", "6.25", "10"), nil, nil, 1_000_000, []),
            ("anthropic", "claude-sonnet-5", "Claude Sonnet 5", rates("2", "10", "0.20", "2.50", "4"), nil, nil, 1_000_000, []),
            ("anthropic", "claude-opus-5-5", "Claude Opus 5.5", rates("4", "20", "0.20", "5", "8"), nil, nil, 1_000_000, []),
            ("anthropic", "claude-sonnet-5-5", "Claude Sonnet 5.5", rates("2", "10", "0.10", "2.50", "4"), nil, nil, 1_000_000, []),
            // OpenAI
            ("openai", "gpt-5", "GPT-5", rates("1.25", "10", "0.125"), nil, nil, 400_000, []),
            ("openai", "gpt-5-mini", "GPT-5 Mini", rates("0.25", "2", "0.025"), nil, nil, 400_000, [])
        ]

        var byProvider: [String: [String: ModelPricingEntry]] = [:]
        for row in rows {
            byProvider[row.provider, default: [:]][row.id] = ModelPricingEntry(
                providerID: row.provider,
                modelID: row.id,
                displayName: row.name,
                baseRates: row.base,
                contextThresholdTokens: row.threshold,
                aboveThreshold: row.above,
                contextWindowTokens: row.ctx,
                effectiveDateSchedules: row.schedules,
                sourceTier: .bundled
            )
        }

        return PricingCatalog(
            schemaVersion: PricingCatalog.currentSchemaVersion,
            generatedAt: snapshotDate,
            primarySource: .bundled,
            entriesByProvider: byProvider
        )
    }()

    private static func rates(
        _ input: String, _ output: String, _ cacheRead: String? = nil,
        _ cacheWrite5m: String? = nil, _ cacheWrite1h: String? = nil
    ) -> ModelPricingTierRates {
        ModelPricingTierRates(
            inputPerMillion: dec(input),
            outputPerMillion: dec(output),
            cacheReadPerMillion: cacheRead.map(dec),
            cacheWrite5mPerMillion: cacheWrite5m.map(dec),
            cacheWrite1hPerMillion: cacheWrite1h.map(dec)
        )
    }

    private static func dec(_ literal: String) -> Decimal {
        guard let value = Decimal(string: literal, locale: Locale(identifier: "en_US_POSIX")) else {
            preconditionFailure("Invalid bundled decimal literal: \(literal)")
        }
        return value
    }
}

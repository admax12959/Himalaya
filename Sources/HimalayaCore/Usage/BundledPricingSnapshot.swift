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
    public static let historicalRateSchedules: [String: [EffectiveDateRateSchedule]] = [
        "gemini-4-argon": [
            EffectiveDateRateSchedule(
                effectiveFrom: nil,
                effectiveUntil: gemini4DoublingEffectiveDate,
                baseRates: ModelPricingTierRates(
                    inputPerMillion: dec("2"),
                    outputPerMillion: dec("10"),
                    cacheReadPerMillion: dec("0.10")
                )
            )
        ],
        "gemini-4-carbon": [
            EffectiveDateRateSchedule(
                effectiveFrom: nil,
                effectiveUntil: gemini4DoublingEffectiveDate,
                baseRates: ModelPricingTierRates(
                    inputPerMillion: dec("2"),
                    outputPerMillion: dec("10"),
                    cacheReadPerMillion: dec("0.10")
                )
            )
        ]
    ]

    /// Forward-looking bundled-only rate schedules (`effectiveUntil == nil`) for announced future
    /// price transitions. Applied EXCLUSIVELY when `entry.sourceTier == .bundled` so offline users
    /// get scheduled transitions without EVER hijacking live `models.dev` / `LiteLLM` pricing.
    public static let bundledFutureRateSchedules: [String: [EffectiveDateRateSchedule]] = [
        "gemini-3.8-flash": [
            EffectiveDateRateSchedule(
                effectiveFrom: gemini38FlashDoublingEffectiveDate,
                effectiveUntil: nil,
                baseRates: ModelPricingTierRates(
                    inputPerMillion: dec("1.50"),
                    outputPerMillion: dec("7.50"),
                    cacheReadPerMillion: dec("0.15")
                )
            )
        ]
    ]

    /// Curated offline first-party pricing catalog covering all current Antigravity, Gemini, Claude, and GPT models.
    public static let defaultCatalog: PricingCatalog = {
        let googleModels: [String: ModelPricingEntry] = [
            "gemini-4-neon": ModelPricingEntry(
                providerID: "google",
                modelID: "gemini-4-neon",
                displayName: "Gemini 4 Neon",
                baseRates: ModelPricingTierRates(
                    inputPerMillion: dec("3"),
                    outputPerMillion: dec("15"),
                    cacheReadPerMillion: dec("0.15")
                ),
                contextWindowTokens: 1_048_576,
                sourceTier: .bundled
            ),
            "gemini-4-argon": ModelPricingEntry(
                providerID: "google",
                modelID: "gemini-4-argon",
                displayName: "Gemini 4 Argon",
                baseRates: ModelPricingTierRates(
                    inputPerMillion: dec("4"),
                    outputPerMillion: dec("20"),
                    cacheReadPerMillion: dec("0.20")
                ),
                contextWindowTokens: 1_048_576,
                effectiveDateSchedules: historicalRateSchedules["gemini-4-argon"] ?? [],
                sourceTier: .bundled
            ),
            "gemini-4-carbon": ModelPricingEntry(
                providerID: "google",
                modelID: "gemini-4-carbon",
                displayName: "Gemini 4 Carbon",
                baseRates: ModelPricingTierRates(
                    inputPerMillion: dec("4"),
                    outputPerMillion: dec("20"),
                    cacheReadPerMillion: dec("0.20")
                ),
                contextWindowTokens: 1_048_576,
                effectiveDateSchedules: historicalRateSchedules["gemini-4-carbon"] ?? [],
                sourceTier: .bundled
            ),
            "gemini-4-hydrogen": ModelPricingEntry(
                providerID: "google",
                modelID: "gemini-4-hydrogen",
                displayName: "Gemini 4 Hydrogen",
                baseRates: ModelPricingTierRates(
                    inputPerMillion: dec("1.50"),
                    outputPerMillion: dec("7.50"),
                    cacheReadPerMillion: dec("0.075")
                ),
                contextWindowTokens: 1_048_576,
                sourceTier: .bundled
            ),
            "gemini-3.8-flash": ModelPricingEntry(
                providerID: "google",
                modelID: "gemini-3.8-flash",
                displayName: "Gemini 3.8 Flash",
                baseRates: ModelPricingTierRates(
                    inputPerMillion: dec("0.75"),
                    outputPerMillion: dec("3.75"),
                    cacheReadPerMillion: dec("0.075")
                ),
                contextWindowTokens: 1_048_576,
                effectiveDateSchedules: bundledFutureRateSchedules["gemini-3.8-flash"] ?? [],
                sourceTier: .bundled
            ),
            "gemini-3.5-flash": ModelPricingEntry(
                providerID: "google",
                modelID: "gemini-3.5-flash",
                displayName: "Gemini 3.5 Flash",
                baseRates: ModelPricingTierRates(
                    inputPerMillion: dec("1.50"),
                    outputPerMillion: dec("9"),
                    cacheReadPerMillion: dec("0.15")
                ),
                contextWindowTokens: 1_048_576,
                sourceTier: .bundled
            ),
            "gemini-3.5-flash-lite": ModelPricingEntry(
                providerID: "google",
                modelID: "gemini-3.5-flash-lite",
                displayName: "Gemini 3.5 Flash Lite",
                baseRates: ModelPricingTierRates(
                    inputPerMillion: dec("0.30"),
                    outputPerMillion: dec("2.50"),
                    cacheReadPerMillion: dec("0.03")
                ),
                contextWindowTokens: 1_048_576,
                sourceTier: .bundled
            ),
            "gemini-3.1-pro-preview": ModelPricingEntry(
                providerID: "google",
                modelID: "gemini-3.1-pro-preview",
                displayName: "Gemini 3.1 Pro",
                baseRates: ModelPricingTierRates(
                    inputPerMillion: dec("2"),
                    outputPerMillion: dec("12"),
                    cacheReadPerMillion: dec("0.20")
                ),
                contextThresholdTokens: 200_000,
                aboveThreshold: ModelPricingTierRates(
                    inputPerMillion: dec("4"),
                    outputPerMillion: dec("18"),
                    cacheReadPerMillion: dec("0.40")
                ),
                contextWindowTokens: 1_048_576,
                sourceTier: .bundled
            ),
            "gemini-3.1-flash-lite": ModelPricingEntry(
                providerID: "google",
                modelID: "gemini-3.1-flash-lite",
                displayName: "Gemini 3.1 Flash Lite",
                baseRates: ModelPricingTierRates(
                    inputPerMillion: dec("0.25"),
                    outputPerMillion: dec("1.50"),
                    cacheReadPerMillion: dec("0.025")
                ),
                contextWindowTokens: 1_048_576,
                sourceTier: .bundled
            ),
            "gemini-3-flash-preview": ModelPricingEntry(
                providerID: "google",
                modelID: "gemini-3-flash-preview",
                displayName: "Gemini 3 Flash",
                baseRates: ModelPricingTierRates(
                    inputPerMillion: dec("0.50"),
                    outputPerMillion: dec("3"),
                    cacheReadPerMillion: dec("0.05")
                ),
                contextWindowTokens: 1_048_576,
                sourceTier: .bundled
            )
        ]

        let googleVertexModels: [String: ModelPricingEntry] = [
            "openai/gpt-oss-120b-maas": ModelPricingEntry(
                providerID: "google-vertex",
                modelID: "openai/gpt-oss-120b-maas",
                displayName: "GPT-OSS 120B",
                baseRates: ModelPricingTierRates(
                    inputPerMillion: dec("0.09"),
                    outputPerMillion: dec("0.36")
                ),
                contextWindowTokens: 131_072,
                sourceTier: .bundled
            )
        ]

        let anthropicModels: [String: ModelPricingEntry] = [
            "claude-haiku-4-5": ModelPricingEntry(
                providerID: "anthropic",
                modelID: "claude-haiku-4-5",
                displayName: "Claude Haiku 4.5",
                baseRates: ModelPricingTierRates(
                    inputPerMillion: dec("1"),
                    outputPerMillion: dec("5"),
                    cacheReadPerMillion: dec("0.10"),
                    cacheWrite5mPerMillion: dec("1.25"),
                    cacheWrite1hPerMillion: dec("2")
                ),
                contextWindowTokens: 200_000,
                sourceTier: .bundled
            ),
            "claude-sonnet-4-5": ModelPricingEntry(
                providerID: "anthropic",
                modelID: "claude-sonnet-4-5",
                displayName: "Claude Sonnet 4.5",
                baseRates: ModelPricingTierRates(
                    inputPerMillion: dec("3"),
                    outputPerMillion: dec("15"),
                    cacheReadPerMillion: dec("0.30"),
                    cacheWrite5mPerMillion: dec("3.75"),
                    cacheWrite1hPerMillion: dec("6")
                ),
                contextThresholdTokens: 200_000,
                aboveThreshold: ModelPricingTierRates(
                    inputPerMillion: dec("6"),
                    outputPerMillion: dec("22.50"),
                    cacheReadPerMillion: dec("0.60"),
                    cacheWrite5mPerMillion: dec("7.50"),
                    cacheWrite1hPerMillion: dec("12")
                ),
                contextWindowTokens: 200_000,
                sourceTier: .bundled
            ),
            "claude-opus-4-6": ModelPricingEntry(
                providerID: "anthropic",
                modelID: "claude-opus-4-6",
                displayName: "Claude Opus 4.6",
                baseRates: ModelPricingTierRates(
                    inputPerMillion: dec("5"),
                    outputPerMillion: dec("25"),
                    cacheReadPerMillion: dec("0.50"),
                    cacheWrite5mPerMillion: dec("6.25"),
                    cacheWrite1hPerMillion: dec("10")
                ),
                contextWindowTokens: 1_000_000,
                sourceTier: .bundled
            ),
            "claude-sonnet-4-6": ModelPricingEntry(
                providerID: "anthropic",
                modelID: "claude-sonnet-4-6",
                displayName: "Claude Sonnet 4.6",
                baseRates: ModelPricingTierRates(
                    inputPerMillion: dec("3"),
                    outputPerMillion: dec("15"),
                    cacheReadPerMillion: dec("0.30"),
                    cacheWrite5mPerMillion: dec("3.75"),
                    cacheWrite1hPerMillion: dec("6")
                ),
                contextWindowTokens: 1_000_000,
                sourceTier: .bundled
            ),
            "claude-opus-5": ModelPricingEntry(
                providerID: "anthropic",
                modelID: "claude-opus-5",
                displayName: "Claude Opus 5",
                baseRates: ModelPricingTierRates(
                    inputPerMillion: dec("5"),
                    outputPerMillion: dec("25"),
                    cacheReadPerMillion: dec("0.50"),
                    cacheWrite5mPerMillion: dec("6.25"),
                    cacheWrite1hPerMillion: dec("10")
                ),
                contextWindowTokens: 1_000_000,
                sourceTier: .bundled
            ),
            "claude-sonnet-5": ModelPricingEntry(
                providerID: "anthropic",
                modelID: "claude-sonnet-5",
                displayName: "Claude Sonnet 5",
                baseRates: ModelPricingTierRates(
                    inputPerMillion: dec("2"),
                    outputPerMillion: dec("10"),
                    cacheReadPerMillion: dec("0.20"),
                    cacheWrite5mPerMillion: dec("2.50"),
                    cacheWrite1hPerMillion: dec("4")
                ),
                contextWindowTokens: 1_000_000,
                sourceTier: .bundled
            ),
            "claude-opus-5-5": ModelPricingEntry(
                providerID: "anthropic",
                modelID: "claude-opus-5-5",
                displayName: "Claude Opus 5.5",
                baseRates: ModelPricingTierRates(
                    inputPerMillion: dec("4"),
                    outputPerMillion: dec("20"),
                    cacheReadPerMillion: dec("0.20"),
                    cacheWrite5mPerMillion: dec("5"),
                    cacheWrite1hPerMillion: dec("8")
                ),
                contextWindowTokens: 1_000_000,
                sourceTier: .bundled
            ),
            "claude-sonnet-5-5": ModelPricingEntry(
                providerID: "anthropic",
                modelID: "claude-sonnet-5-5",
                displayName: "Claude Sonnet 5.5",
                baseRates: ModelPricingTierRates(
                    inputPerMillion: dec("2"),
                    outputPerMillion: dec("10"),
                    cacheReadPerMillion: dec("0.10"),
                    cacheWrite5mPerMillion: dec("2.50"),
                    cacheWrite1hPerMillion: dec("4")
                ),
                contextWindowTokens: 1_000_000,
                sourceTier: .bundled
            )
        ]

        let openaiModels: [String: ModelPricingEntry] = [
            "gpt-5": ModelPricingEntry(
                providerID: "openai",
                modelID: "gpt-5",
                displayName: "GPT-5",
                baseRates: ModelPricingTierRates(
                    inputPerMillion: dec("1.25"),
                    outputPerMillion: dec("10"),
                    cacheReadPerMillion: dec("0.125")
                ),
                contextWindowTokens: 400_000,
                sourceTier: .bundled
            ),
            "gpt-5-mini": ModelPricingEntry(
                providerID: "openai",
                modelID: "gpt-5-mini",
                displayName: "GPT-5 Mini",
                baseRates: ModelPricingTierRates(
                    inputPerMillion: dec("0.25"),
                    outputPerMillion: dec("2"),
                    cacheReadPerMillion: dec("0.025")
                ),
                contextWindowTokens: 400_000,
                sourceTier: .bundled
            )
        ]

        return PricingCatalog(
            schemaVersion: PricingCatalog.currentSchemaVersion,
            generatedAt: snapshotDate,
            primarySource: .bundled,
            entriesByProvider: [
                "google": googleModels,
                "google-vertex": googleVertexModels,
                "anthropic": anthropicModels,
                "openai": openaiModels
            ]
        )
    }()

    private static func dec(_ literal: String) -> Decimal {
        guard let value = Decimal(string: literal, locale: Locale(identifier: "en_US_POSIX")) else {
            preconditionFailure("Invalid bundled decimal literal: \(literal)")
        }
        return value
    }
}

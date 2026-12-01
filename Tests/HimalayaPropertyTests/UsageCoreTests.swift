import Foundation
import Testing
import HimalayaCore

@Suite("UsageCore Unit & Property Tests")
struct UsageCoreTests {

    private func dec(_ literal: String) -> Decimal {
        Decimal(string: literal, locale: Locale(identifier: "en_US_POSIX"))!
    }

    private func utcCalendar() -> Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        return cal
    }

    // MARK: - 1. ModelIDNormalizer Tests

    @Test("ModelIDNormalizer handles cross-namespace routing without stripping target slash")
    func testCrossNamespaceRouting() {
        let inputs = [
            "MODEL_OPENAI_GPT_OSS_120B_MEDIUM",
            "gpt-oss-120b-medium",
            "openai/gpt-oss-120b-maas",
            "google-vertex/openai/gpt-oss-120b-maas",
            "vertex_ai/openai/gpt-oss-120b-maas",
            "GPT-OSS 120B (Medium)",
            "GPT-OSS 120B (中)"
        ]
        for input in inputs {
            let norm = ModelIDNormalizer.normalize(input)
            #expect(!norm.isDenylisted, "Expected \(input) not denylisted")
            #expect(norm.canonicalFamilyID == "openai/gpt-oss-120b-maas", "Failed for \(input)")
            #expect(norm.explicitProviderID == "google-vertex", "Failed provider for \(input)")
            #expect(norm.preferredProviders.first == "google-vertex")
        }
    }

    @Test("ModelIDNormalizer bounded fixed-point stripping resolves stacked suffixes and aliases")
    func testStackedSuffixesAndAliases() {
        // Stacked effort + tiered + prefix + version dots + dates + Bedrock versions
        #expect(ModelIDNormalizer.normalize("gemini-4-hydrogen-tiered-high").canonicalFamilyID == "gemini-4-hydrogen")
        #expect(ModelIDNormalizer.normalize("gemini-4-hydrogen-tiered-xhigh").canonicalFamilyID == "gemini-4-hydrogen")
        #expect(ModelIDNormalizer.normalize("gemini-3.8-flash-tiered").canonicalFamilyID == "gemini-3.8-flash")
        #expect(ModelIDNormalizer.normalize("gemini-3.8-flash-safety-le-minimal").canonicalFamilyID == "gemini-3.8-flash")
        #expect(ModelIDNormalizer.normalize("claude-opus-5-5-medium").canonicalFamilyID == "claude-opus-5-5")
        #expect(ModelIDNormalizer.normalize("claude-sonnet-5.5-extra-low").canonicalFamilyID == "claude-sonnet-5-5")
        #expect(ModelIDNormalizer.normalize("claude-sonnet-4.6-thinking").canonicalFamilyID == "claude-sonnet-4-6")
        #expect(ModelIDNormalizer.normalize("us.anthropic.claude-sonnet-4-5-20250929-v1:0").canonicalFamilyID == "claude-sonnet-4-5")
        #expect(ModelIDNormalizer.normalize("google-vertex/claude-opus-4-6@default").canonicalFamilyID == "claude-opus-4-6")
        #expect(ModelIDNormalizer.normalize("anthropic/claude-sonnet-4-5@20250929").canonicalFamilyID == "claude-sonnet-4-5")
        #expect(ModelIDNormalizer.normalize("gpt-5-2025-08-07").canonicalFamilyID == "gpt-5")

        // Post-strip orchestrator / worker / placeholder aliases
        #expect(ModelIDNormalizer.normalize("gemini-pro-orchestrator").canonicalFamilyID == "gemini-4-carbon")
        #expect(ModelIDNormalizer.normalize("gemini-pro-orchestrator-argon").canonicalFamilyID == "gemini-4-argon")
        #expect(ModelIDNormalizer.normalize("gemini-pro-orchestrator-argon-high").canonicalFamilyID == "gemini-4-argon")
        #expect(ModelIDNormalizer.normalize("gemini-pro-orchestrator-g1-pro").canonicalFamilyID == "gemini-4-argon")
        #expect(ModelIDNormalizer.normalize("gemini-pro-orchestrator-neon").canonicalFamilyID == "gemini-4-neon")
        #expect(ModelIDNormalizer.normalize("gemini-flash-worker-agy").canonicalFamilyID == "gemini-4-hydrogen")
        #expect(ModelIDNormalizer.normalize("gemini-3-flash-a").canonicalFamilyID == "gemini-3.5-flash")
        #expect(ModelIDNormalizer.normalize("gemini-3-flash-b").canonicalFamilyID == "gemini-3.5-flash")

        // Placeholders across families
        #expect(ModelIDNormalizer.normalize("MODEL_PLACEHOLDER_M26").canonicalFamilyID == "claude-opus-4-6")
        #expect(ModelIDNormalizer.normalize("MODEL_PLACEHOLDER_M35").canonicalFamilyID == "claude-sonnet-4-6")
        #expect(ModelIDNormalizer.normalize("MODEL_PLACEHOLDER_M400").canonicalFamilyID == "claude-opus-5-5")
        #expect(ModelIDNormalizer.normalize("MODEL_PLACEHOLDER_M405").canonicalFamilyID == "claude-sonnet-5-5")
        #expect(ModelIDNormalizer.normalize("MODEL_PLACEHOLDER_M532").canonicalFamilyID == "gemini-4-neon")
        #expect(ModelIDNormalizer.normalize("MODEL_PLACEHOLDER_M417").canonicalFamilyID == "gemini-4-argon")
        #expect(ModelIDNormalizer.normalize("MODEL_PLACEHOLDER_M427").canonicalFamilyID == "gemini-4-carbon")
        #expect(ModelIDNormalizer.normalize("MODEL_PLACEHOLDER_M525").canonicalFamilyID == "gemini-4-hydrogen")
        #expect(ModelIDNormalizer.normalize("MODEL_PLACEHOLDER_M669").canonicalFamilyID == "gemini-4-hydrogen")
        #expect(ModelIDNormalizer.normalize("MODEL_PLACEHOLDER_M318").canonicalFamilyID == "gemini-3.8-flash")
        #expect(ModelIDNormalizer.normalize("MODEL_PLACEHOLDER_M16").canonicalFamilyID == "gemini-3.1-pro-preview")
        #expect(ModelIDNormalizer.normalize("MODEL_PLACEHOLDER_M18").canonicalFamilyID == "gemini-3-flash-preview")
        #expect(ModelIDNormalizer.normalize("MODEL_PLACEHOLDER_M84").canonicalFamilyID == "gemini-3.5-flash")

        // Path A & Path B convergence
        let pathA = ModelIDNormalizer.normalize("gemini-4-neon")
        let pathB = ModelIDNormalizer.normalize("gemini-4-neon-xhigh")
        let display = ModelIDNormalizer.normalize("Gemini 4 Neon (Extra High / 超高)")
        #expect(pathA.canonicalFamilyID == pathB.canonicalFamilyID)
        #expect(pathA.canonicalFamilyID == display.canonicalFamilyID)
        #expect(pathA.preferredProviders == ["google", "google-vertex"])
    }

    @Test("ModelIDNormalizer hard denylist blocks bare/routing tokens even after suffix stripping")
    func testHardDenylist() {
        let denied = [
            "",
            "   ",
            "default",
            "gemini-default",
            "auto",
            "mini",
            "chat",
            "base",
            "claude",
            "anthropic",
            "gemini",
            "model",
            "router",
            "unknown",
            "gemini-high",
            "claude-thinking",
            "default-medium",
            "gemini-default-low"
        ]
        for token in denied {
            let norm = ModelIDNormalizer.normalize(token)
            #expect(norm.isDenylisted, "Expected denylisted for '\(token)'")
            #expect(norm.preferredProviders.isEmpty, "Expected empty providers for '\(token)'")
            #expect(BundledPricingSnapshot.defaultCatalog.resolvePricing(for: token) == nil)
        }

        // Display label fallback recovers concrete model when rawModelID is denylisted
        let recovered = ModelIDNormalizer.normalize(rawModelID: "gemini-default", displayLabel: "Gemini 4 Neon (High)")
        #expect(!recovered.isDenylisted)
        #expect(recovered.canonicalFamilyID == "gemini-4-neon")
    }

    @Test("ModelIDNormalizer subscription and regional markup rejection predicates")
    func testSubscriptionAndRegionalPredicates() {
        #expect(ModelIDNormalizer.isSubscriptionOrFreeKey("github_copilot/gemini-4-argon"))
        #expect(ModelIDNormalizer.isSubscriptionOrFreeKey("opencode/claude-sonnet-4-6-free"))
        #expect(ModelIDNormalizer.isSubscriptionOrFreeKey("kimi-for-coding/k2"))
        #expect(!ModelIDNormalizer.isSubscriptionOrFreeKey("gemini-4-argon"))

        #expect(ModelIDNormalizer.hasRegionalMarkupPrefix("us.anthropic.claude-sonnet-4-6"))
        #expect(ModelIDNormalizer.hasRegionalMarkupPrefix("eu.anthropic.claude-opus-4-6"))
        #expect(ModelIDNormalizer.hasRegionalMarkupPrefix("apac.anthropic.claude-sonnet-4-5"))
        #expect(ModelIDNormalizer.hasRegionalMarkupPrefix("us-gov.anthropic.claude-sonnet-4-5"))
        #expect(ModelIDNormalizer.hasRegionalMarkupPrefix("vertex_ai/jp.gemini-4-neon"))
        #expect(!ModelIDNormalizer.hasRegionalMarkupPrefix("anthropic/claude-opus-4-6"))
        #expect(!ModelIDNormalizer.hasRegionalMarkupPrefix("gemini/gemini-4-neon"))
    }

    @Test("Property: ModelIDNormalizer terminates cleanly on adversarial suffix chains and is idempotent")
    func testNormalizerTerminationAndIdempotenceProperty() {
        // Adversarial chain far exceeding maxFixedPointIterations
        let adversarial = "gemini-4-neon" + String(repeating: "-high-medium-low-tiered", count: 20)
        let advNorm = ModelIDNormalizer.normalize(adversarial)
        #expect(!advNorm.canonicalFamilyID.isEmpty)

        var rng = SplitMix64(seed: 0xC0DE_1234_5678_9ABC)
        let prefixes = ["", "google/", "gemini/", "vertex_ai/", "google-vertex/", "anthropic/", "us.anthropic.", "openai/"]
        let bases = [
            "gemini-4-neon", "gemini-4-argon", "gemini-4-carbon", "gemini-4-hydrogen",
            "gemini-3.8-flash", "gemini-3.5-flash", "gemini-3.1-pro-preview", "gemini-3-flash-preview",
            "claude-sonnet-4-5", "claude-opus-4-6", "claude-sonnet-4-6", "claude-opus-5-5", "claude-sonnet-5-5",
            "gpt-5", "MODEL_PLACEHOLDER_M532", "MODEL_OPENAI_GPT_OSS_120B_MEDIUM",
            "gemini-pro-orchestrator-argon", "gemini-default", "auto", "unknown"
        ]
        let suffixes = ["", "-high", "-medium", "-low", "-xhigh", "-extra-low", "-minimal", "-thinking", "-tiered", "-safety-le", "-20250929", "-2026-11-15"]

        for _ in 0..<500 {
            let prefix = rng.pick(from: prefixes)
            let base = rng.pick(from: bases)
            let s1 = rng.pick(from: suffixes)
            let s2 = rng.pick(from: suffixes)
            let raw = base.hasPrefix("MODEL_") ? base : "\(prefix)\(base)\(s1)\(s2)"

            let first = ModelIDNormalizer.normalize(raw)
            let second = ModelIDNormalizer.normalize(first.canonicalFamilyID)
            #expect(second.canonicalFamilyID == first.canonicalFamilyID, "Non-idempotent for '\(raw)' -> '\(first.canonicalFamilyID)' -> '\(second.canonicalFamilyID)'")
            #expect(second.isDenylisted == first.isDenylisted)
        }
    }

    // MARK: - 2. PricingCatalog & BundledPricingSnapshot Tests

    @Test("BundledPricingSnapshot covers all required models and satisfies plausibility gate")
    func testBundledPricingSnapshotCompleteness() {
        let catalog = BundledPricingSnapshot.defaultCatalog
        #expect(catalog.isPlausibleRefresh())

        let requiredModels = [
            "gemini-4-neon",
            "gemini-4-argon",
            "gemini-4-carbon",
            "gemini-4-hydrogen",
            "gemini-3.8-flash",
            "gemini-3.5-flash",
            "gemini-3.1-pro-preview",
            "gemini-3-flash-preview",
            "claude-haiku-4-5",
            "claude-sonnet-4-5",
            "claude-opus-4-6",
            "claude-sonnet-4-6",
            "claude-opus-5",
            "claude-sonnet-5",
            "claude-opus-5-5",
            "claude-sonnet-5-5",
            "openai/gpt-oss-120b-maas",
            "gpt-5"
        ]

        let dec2026 = BundledPricingSnapshot.gemini4DoublingEffectiveDate
        for model in requiredModels {
            let resolved = catalog.resolvePricing(for: model, at: dec2026)
            #expect(resolved != nil, "Bundled catalog missing required model: \(model)")
            #expect(resolved?.baseRates.isValid == true)
            #expect(resolved?.baseRates.isZeroPriced == false)
        }
    }

    @Test("Effective-date RateSchedule applies exact historical rates before cutoff and current rates at/after cutoff")
    func testEffectiveDateRateSchedules() throws {
        let catalog = BundledPricingSnapshot.defaultCatalog
        let beforeDec2026 = Date(timeIntervalSince1970: 1_796_083_199) // 2026-11-30T23:59:59Z
        let atDec2026 = Date(timeIntervalSince1970: 1_796_083_200)     // 2026-12-01T00:00:00Z
        let beforeJan2027 = Date(timeIntervalSince1970: 1_798_761_599) // 2026-12-31T23:59:59Z
        let atJan2027 = Date(timeIntervalSince1970: 1_798_761_600)     // 2027-01-01T00:00:00Z

        for model in ["gemini-4-argon", "gemini-4-carbon"] {
            let hist = try #require(catalog.resolvePricing(for: model, at: beforeDec2026))
            #expect(hist.provenance == .priced(.rateSchedule))
            #expect(hist.baseRates.inputPerMillion == dec("2"))
            #expect(hist.baseRates.outputPerMillion == dec("10"))
            #expect(hist.baseRates.cacheReadPerMillion == dec("0.10"))

            let curr = try #require(catalog.resolvePricing(for: model, at: atDec2026))
            #expect(curr.provenance == .priced(.bundled))
            #expect(curr.baseRates.inputPerMillion == dec("4"))
            #expect(curr.baseRates.outputPerMillion == dec("20"))
            #expect(curr.baseRates.cacheReadPerMillion == dec("0.20"))
        }

        let flash2026 = try #require(catalog.resolvePricing(for: "gemini-3.8-flash", at: beforeJan2027))
        #expect(flash2026.provenance == .priced(.bundled))
        #expect(flash2026.baseRates.inputPerMillion == dec("0.75"))
        #expect(flash2026.baseRates.outputPerMillion == dec("3.75"))
        #expect(flash2026.baseRates.cacheReadPerMillion == dec("0.075"))

        let flashNoTimestamp = try #require(catalog.resolvePricing(for: "gemini-3.8-flash", at: nil))
        #expect(flashNoTimestamp.provenance == .priced(.bundled))
        #expect(flashNoTimestamp.baseRates.inputPerMillion == dec("0.75"))
        #expect(flashNoTimestamp.baseRates.outputPerMillion == dec("3.75"))
        #expect(flashNoTimestamp.baseRates.cacheReadPerMillion == dec("0.075"))

        let flash2027 = try #require(catalog.resolvePricing(for: "gemini-3.8-flash", at: atJan2027))
        #expect(flash2027.provenance == .priced(.rateSchedule))
        #expect(flash2027.baseRates.inputPerMillion == dec("1.50"))
        #expect(flash2027.baseRates.outputPerMillion == dec("7.50"))
        #expect(flash2027.baseRates.cacheReadPerMillion == dec("0.15"))
    }

    @Test("Regression [Carbon HIGH-2 + LOW-1]: live models.dev gemini-3.8-flash is never hijacked, smokeSample latestPricedTimestamp matches historical rates, and Claude 5/Haiku 4.5 bundled")
    func testGemini38FlashRemoteNotHijackedAndSmokeSampleRatesMatch() throws {
        let beforeJan2027 = Date(timeIntervalSince1970: 1_798_761_599) // 2026-12-31T23:59:59Z
        let atJan2027 = Date(timeIntervalSince1970: 1_798_761_600)     // 2027-01-01T00:00:00Z
        let dec2026 = Date(timeIntervalSince1970: 1_796_126_400)       // 2026-12-01T12:00:00Z
        let beforeDec2026 = Date(timeIntervalSince1970: 1_795_608_000) // 2026-11-25T12:00:00Z

        let remoteJSON = Data(
            """
            {
              "anthropic": {
                "models": {
                  "claude-opus-4-6": {
                    "name": "Claude Opus 4.6",
                    "cost": { "input": 5, "output": 25, "cache_read": 0.5, "cache_write": 6.25 }
                  }
                }
              },
              "google": {
                "models": {
                  "gemini-3.8-flash": {
                    "name": "Gemini 3.8 Flash",
                    "cost": { "input": 0.80, "output": 4.00, "cache_read": 0.08 }
                  },
                  "gemini-4-argon": {
                    "name": "Gemini 4 Argon",
                    "cost": { "input": 4, "output": 20, "cache_read": 0.20 }
                  }
                }
              }
            }
            """.utf8
        )

        let parsedRemote = try PricingCatalog.parseModelsDevJSON(remoteJSON, generatedAt: dec2026)
        let merged = parsedRemote.mergingFallbackPricing(from: BundledPricingSnapshot.defaultCatalog)

        // 1. Live models.dev pricing for gemini-3.8-flash MUST NOT be hijacked before OR after 2027-01-01!
        let remoteFlash2026 = try #require(merged.resolvePricing(for: "gemini-3.8-flash", at: beforeJan2027))
        #expect(remoteFlash2026.provenance == .priced(.modelsDev))
        #expect(remoteFlash2026.baseRates.inputPerMillion == dec("0.80"))
        #expect(remoteFlash2026.baseRates.outputPerMillion == dec("4.00"))
        #expect(remoteFlash2026.baseRates.cacheReadPerMillion == dec("0.08"))

        let remoteFlash2027 = try #require(merged.resolvePricing(for: "gemini-3.8-flash", at: atJan2027))
        #expect(remoteFlash2027.provenance == .priced(.modelsDev))
        #expect(remoteFlash2027.baseRates.inputPerMillion == dec("0.80"))
        #expect(remoteFlash2027.baseRates.outputPerMillion == dec("4.00"))

        let remoteFlashNil = try #require(merged.resolvePricing(for: "gemini-3.8-flash", at: nil))
        #expect(remoteFlashNil.provenance == .priced(.modelsDev))
        #expect(remoteFlashNil.baseRates.inputPerMillion == dec("0.80"))

        // 2. Historical window (`effectiveUntil <= generatedAt`) on gemini-4-argon IS preserved on merged remote catalog!
        let remoteArgonHist = try #require(merged.resolvePricing(for: "gemini-4-argon", at: beforeDec2026))
        #expect(remoteArgonHist.provenance == .priced(.rateSchedule))
        #expect(remoteArgonHist.baseRates.inputPerMillion == dec("2"))
        #expect(remoteArgonHist.baseRates.outputPerMillion == dec("10"))
        #expect(remoteArgonHist.baseRates.cacheReadPerMillion == dec("0.10"))

        let remoteArgonCurr = try #require(merged.resolvePricing(for: "gemini-4-argon", at: dec2026))
        #expect(remoteArgonCurr.provenance == .priced(.modelsDev))
        #expect(remoteArgonCurr.baseRates.inputPerMillion == dec("4"))

        // 3. smokeSample gemini-4-argon & gemini-4-carbon latestPricedTimestamp resolves to historical $2/$10/$0.10!
        let smoke = UsageAggregateSnapshot.smokeSample
        for familyID in ["gemini-4-argon", "gemini-4-carbon"] {
            let summary = try #require(smoke.models.first(where: { $0.canonicalFamilyID == familyID }))
            #expect(summary.costProvenance == .priced(.rateSchedule))
            let latestTS = try #require(summary.latestPricedTimestamp)
            #expect(latestTS < BundledPricingSnapshot.gemini4DoublingEffectiveDate)

            let resolvedAtLatest = try #require(
                BundledPricingSnapshot.defaultCatalog.resolvePricing(
                    for: summary.canonicalFamilyID,
                    displayLabel: summary.displayName,
                    at: latestTS
                )
            )
            #expect(resolvedAtLatest.provenance == .priced(.rateSchedule))
            #expect(resolvedAtLatest.baseRates.inputPerMillion == dec("2"))
            #expect(resolvedAtLatest.baseRates.outputPerMillion == dec("10"))
            #expect(resolvedAtLatest.baseRates.cacheReadPerMillion == dec("0.10"))
        }

        // 4. [LOW-1] Bundled snapshot and normalizer include Claude Opus 5, Sonnet 5, and Haiku 4.5.
        let opus5 = try #require(BundledPricingSnapshot.defaultCatalog.resolvePricing(for: "claude-opus-5-thinking"))
        #expect(opus5.displayName == "Claude Opus 5")
        #expect(ModelIDNormalizer.displayName(for: "claude-opus-5") == "Claude Opus 5")
        #expect(opus5.baseRates.inputPerMillion == dec("5"))
        #expect(opus5.baseRates.outputPerMillion == dec("25"))
        #expect(opus5.baseRates.cacheReadPerMillion == dec("0.50"))
        #expect(opus5.baseRates.cacheWrite5mPerMillion == dec("6.25"))
        #expect(opus5.baseRates.cacheWrite1hPerMillion == dec("10"))

        let sonnet5 = try #require(BundledPricingSnapshot.defaultCatalog.resolvePricing(for: "claude-sonnet-5"))
        #expect(sonnet5.displayName == "Claude Sonnet 5")
        #expect(ModelIDNormalizer.displayName(for: "claude-sonnet-5") == "Claude Sonnet 5")
        #expect(sonnet5.baseRates.inputPerMillion == dec("2"))
        #expect(sonnet5.baseRates.outputPerMillion == dec("10"))
        #expect(sonnet5.baseRates.cacheReadPerMillion == dec("0.20"))
        #expect(sonnet5.baseRates.cacheWrite5mPerMillion == dec("2.50"))
        #expect(sonnet5.baseRates.cacheWrite1hPerMillion == dec("4"))

        let haiku45 = try #require(BundledPricingSnapshot.defaultCatalog.resolvePricing(for: "claude-haiku-4.5-20251001"))
        #expect(haiku45.canonicalFamilyID == "claude-haiku-4-5")
        #expect(haiku45.displayName == "Claude Haiku 4.5")
        #expect(ModelIDNormalizer.displayName(for: "claude-haiku-4-5") == "Claude Haiku 4.5")
        #expect(haiku45.baseRates.inputPerMillion == dec("1"))
        #expect(haiku45.baseRates.outputPerMillion == dec("5"))
        #expect(haiku45.baseRates.cacheReadPerMillion == dec("0.10"))
        #expect(haiku45.baseRates.cacheWrite5mPerMillion == dec("1.25"))
        #expect(haiku45.baseRates.cacheWrite1hPerMillion == dec("2"))
    }

    @Test("models.dev parser selectively decodes 5 providers into exact Decimal, parses tiers, and rejects invalid/free entries")
    func testModelsDevSelectiveParser() throws {
        let json = """
        {
          "anthropic": {
            "models": {
              "claude-opus-4-6": {
                "name": "Claude Opus 4.6",
                "cost": { "input": 5, "output": 25, "cache_read": 0.5, "cache_write": 6.25 },
                "limit": { "context": 1000000 }
              },
              "claude-bad-negative": {
                "cost": { "input": -1, "output": 10 }
              },
              "claude-bad-nan": {
                "cost": { "input": "NaN", "output": 10 }
              },
              "claude-free-zero": {
                "cost": { "input": 0, "output": 0 }
              }
            }
          },
          "google": {
            "models": {
              "gemini-4-neon": {
                "name": "Gemini 4 Neon",
                "cost": { "input": 3, "output": 15, "cache_read": 0.15 },
                "limit": { "context": 1048576 }
              },
              "gemini-4-argon": {
                "name": "Gemini 4 Argon",
                "cost": { "input": 4, "output": 20, "cache_read": 0.2 }
              },
              "gemini-3.1-pro-preview": {
                "name": "Gemini 3.1 Pro",
                "cost": {
                  "input": 2,
                  "output": 12,
                  "cache_read": 0.2,
                  "tiers": [
                    { "tier": { "type": "context", "size": 150000 }, "input": 4, "output": 18, "cache_read": 0.4 }
                  ],
                  "context_over_200k": { "input": 5, "output": 20, "cache_read": 0.5 }
                }
              },
              "gemini-legacy-over200k": {
                "cost": {
                  "input": 1.25,
                  "output": 10,
                  "context_over_200k": { "input": 2.5, "output": 15, "cache_read": 0.25 }
                }
              }
            }
          },
          "google-vertex": {
            "models": {
              "openai/gpt-oss-120b-maas": {
                "name": "GPT-OSS 120B",
                "cost": { "input": 0.09, "output": 0.36 }
              },
              "claude-sonnet-4-6@default": {
                "name": "Claude Sonnet 4.6",
                "cost": { "input": 3, "output": 15, "cache_read": 0.3, "cache_write": 3.75 }
              }
            }
          },
          "github-copilot": {
            "models": {
              "gemini-4-argon": { "cost": { "input": 0, "output": 0 } }
            }
          },
          "fireworks-ai": {
            "models": {
              "fireworks-ai-default": { "cost": { "input": 0.1, "output": 0.2 } }
            }
          }
        }
        """

        let catalog = try PricingCatalog.parseModelsDevJSON(Data(json.utf8), generatedAt: BundledPricingSnapshot.snapshotDate)
        #expect(catalog.isPlausibleRefresh())
        #expect(catalog.providerIDs == Set(["anthropic", "google", "google-vertex"]))
        #expect(catalog.entry(providerID: "github-copilot", modelID: "gemini-4-argon") == nil)
        #expect(catalog.entry(providerID: "fireworks-ai", modelID: "fireworks-ai-default") == nil)
        #expect(catalog.entry(providerID: "anthropic", modelID: "claude-bad-negative") == nil)
        #expect(catalog.entry(providerID: "anthropic", modelID: "claude-bad-nan") == nil)
        #expect(catalog.entry(providerID: "anthropic", modelID: "claude-free-zero") == nil)

        // Exact Decimal precision (zero Double drift on 0.15 / 0.09 / 0.36)
        let neon = try #require(catalog.resolvePricing(for: "gemini-4-neon"))
        #expect(neon.provenance == .priced(.modelsDev))
        #expect(neon.baseRates.cacheReadPerMillion == dec("0.15"))

        // Structured `tiers` wins over `context_over_200k`
        let pro = try #require(catalog.resolvePricing(for: "gemini-3.1-pro-preview"))
        #expect(pro.contextThresholdTokens == 150_000)
        #expect(pro.aboveThreshold?.inputPerMillion == dec("4"))

        // Legacy `context_over_200k` fallback sets threshold = 200_000
        let legacy = try #require(catalog.resolvePricing(for: "gemini-legacy-over200k"))
        #expect(legacy.contextThresholdTokens == 200_000)
        #expect(legacy.aboveThreshold?.inputPerMillion == dec("2.5"))

        // Cross-namespace Vertex model resolves directly
        let oss = try #require(catalog.resolvePricing(for: "MODEL_OPENAI_GPT_OSS_120B_MEDIUM"))
        #expect(oss.matchedProviderID == "google-vertex")
        #expect(oss.baseRates.inputPerMillion == dec("0.09"))
        #expect(oss.baseRates.outputPerMillion == dec("0.36"))

        // Even with a fresh models.dev catalog (lacking historical dates), Nov 2026 argon honors RateSchedule!
        let novArgon = try #require(catalog.resolvePricing(for: "gemini-4-argon", at: Date(timeIntervalSince1970: 1_796_000_000)))
        #expect(novArgon.provenance == .priced(.rateSchedule))
        #expect(novArgon.baseRates.inputPerMillion == dec("2"))

        // mergingFallbackPricing preserves models omitted from models.dev (e.g. claude-sonnet-4-5)
        #expect(catalog.resolvePricing(for: "claude-sonnet-4-5") == nil)
        let merged = catalog.mergingFallbackPricing(from: BundledPricingSnapshot.defaultCatalog)
        let sonnet45 = try #require(merged.resolvePricing(for: "claude-sonnet-4-5"))
        #expect(sonnet45.provenance == .priced(.bundled))
        #expect(sonnet45.baseRates.inputPerMillion == dec("3"))
        // And retains modelsDev pricing for models present in models.dev
        #expect(merged.resolvePricing(for: "gemini-4-neon")?.provenance == .priced(.modelsDev))

        // Codable round-trip equality
        let encoded = try JSONEncoder().encode(merged)
        let decoded = try JSONDecoder().decode(PricingCatalog.self, from: encoded)
        #expect(decoded == merged)
    }

    @Test("isPlausibleRefresh requires BOTH anthropic and google priced models")
    func testPlausibilityGate() throws {
        let anthropicOnlyJSON = """
        { "anthropic": { "models": { "claude-opus-4-6": { "cost": { "input": 5, "output": 25 } } } } }
        """
        let googleOnlyJSON = """
        { "google": { "models": { "gemini-4-neon": { "cost": { "input": 3, "output": 15 } } } } }
        """
        let catA = try PricingCatalog.parseModelsDevJSON(Data(anthropicOnlyJSON.utf8))
        let catG = try PricingCatalog.parseModelsDevJSON(Data(googleOnlyJSON.utf8))
        #expect(!catA.isPlausibleRefresh())
        #expect(!catG.isPlausibleRefresh())
    }

    @Test("LiteLLM parser enforces provider whitelist, strips prefixes, rejects regional markup & $0 subscription keys")
    func testLiteLLMParser() throws {
        let json = """
        {
          "sample_spec": {
            "input_cost_per_token": "float",
            "output_cost_per_token": "float"
          },
          "claude-sonnet-4-5-20250929": {
            "litellm_provider": "anthropic",
            "input_cost_per_token": 3e-06,
            "output_cost_per_token": 1.5e-05,
            "cache_read_input_token_cost": 3e-07,
            "cache_creation_input_token_cost": 3.75e-06,
            "cache_creation_input_token_cost_above_1hr": 6e-06,
            "input_cost_per_token_above_200k_tokens": 6e-06,
            "output_cost_per_token_above_200k_tokens": 2.25e-05
          },
          "us.anthropic.claude-sonnet-4-5-20250929-v1:0": {
            "litellm_provider": "anthropic",
            "input_cost_per_token": 3.3e-06,
            "output_cost_per_token": 1.65e-05
          },
          "gemini/gemini-4-neon": {
            "litellm_provider": "gemini",
            "input_cost_per_token": 3e-06,
            "output_cost_per_token": 1.5e-05,
            "cache_read_input_token_cost": 1.5e-07
          },
          "vertex_ai/openai/gpt-oss-120b-maas": {
            "litellm_provider": "vertex_ai",
            "input_cost_per_token": 9e-08,
            "output_cost_per_token": 3.6e-07
          },
          "github_copilot/gemini-4-argon": {
            "litellm_provider": "github_copilot",
            "input_cost_per_token": 0,
            "output_cost_per_token": 0
          },
          "gmi/gemini-4-argon": {
            "litellm_provider": "gmi",
            "input_cost_per_token": 2e-06,
            "output_cost_per_token": 1e-05
          },
          "databricks/claude-opus-4-6": {
            "litellm_provider": "databricks",
            "input_cost_per_token": 2.49998e-06,
            "output_cost_per_token": 1.25e-05
          }
        }
        """

        let catalog = try PricingCatalog.parseLiteLLMJSON(Data(json.utf8), generatedAt: BundledPricingSnapshot.snapshotDate)
        #expect(catalog.isPlausibleRefresh())

        let sonnet45 = try #require(catalog.resolvePricing(for: "claude-sonnet-4-5"))
        #expect(sonnet45.provenance == .priced(.liteLLM))
        #expect(sonnet45.baseRates.inputPerMillion == dec("3"))
        #expect(sonnet45.baseRates.outputPerMillion == dec("15"))
        #expect(sonnet45.baseRates.cacheReadPerMillion == dec("0.3"))
        #expect(sonnet45.baseRates.cacheWrite5mPerMillion == dec("3.75"))
        #expect(sonnet45.baseRates.cacheWrite1hPerMillion == dec("6"))
        #expect(sonnet45.contextThresholdTokens == 200_000)
        #expect(sonnet45.aboveThreshold?.inputPerMillion == dec("6"))

        let neon = try #require(catalog.resolvePricing(for: "gemini-4-neon"))
        #expect(neon.matchedProviderID == "google")
        #expect(neon.baseRates.inputPerMillion == dec("3"))
        #expect(neon.baseRates.cacheReadPerMillion == dec("0.15"))

        let oss = try #require(catalog.resolvePricing(for: "MODEL_OPENAI_GPT_OSS_120B_MEDIUM"))
        #expect(oss.matchedProviderID == "google-vertex")
        #expect(oss.baseRates.inputPerMillion == dec("0.09"))
        #expect(oss.baseRates.outputPerMillion == dec("0.36"))

        // Rejected third-party & regional markup entries
        #expect(catalog.resolvePricing(for: "gemini-4-argon") == nil)
        #expect(catalog.resolvePricing(for: "claude-opus-4-6") == nil)
        #expect(catalog.entry(providerID: "anthropic", modelID: "us.anthropic.claude-sonnet-4-5-20250929-v1:0") == nil)
    }

    @Test("PricingCatalog parsers reject empty and malformed JSON with typed errors")
    func testParserErrorHandling() {
        #expect(throws: PricingCatalogParseError.emptyPayload) {
            _ = try PricingCatalog.parseModelsDevJSON(Data())
        }
        #expect(throws: PricingCatalogParseError.invalidJSON) {
            _ = try PricingCatalog.parseModelsDevJSON(Data("not json".utf8))
        }
        #expect(throws: PricingCatalogParseError.emptyPayload) {
            _ = try PricingCatalog.parseLiteLLMJSON(Data())
        }
        #expect(throws: PricingCatalogParseError.invalidJSON) {
            _ = try PricingCatalog.parseLiteLLMJSON(Data("[1,2,3]".utf8))
        }
    }

    // MARK: - 3. UsageAggregator Cost & Metric Formula Tests

    @Test("UsageAggregator computes >200k per-request threshold, proportional cacheRead fallback, 1.6x cacheWrite1h fallback, and zero double-billing of thinking")
    func testCostFormulasAndFallbacks() throws {
        // Custom model with >200k tier missing cacheReadAboveThreshold and missing cacheWrite1h
        let customEntry = ModelPricingEntry(
            providerID: "anthropic",
            modelID: "claude-custom-longctx",
            displayName: "Claude Custom LongCtx",
            baseRates: ModelPricingTierRates(
                inputPerMillion: dec("2"),
                outputPerMillion: dec("10"),
                cacheReadPerMillion: dec("0.20"),
                cacheWrite5mPerMillion: dec("2.50"),
                cacheWrite1hPerMillion: nil // triggers 1.6x -> 4.00
            ),
            contextThresholdTokens: 200_000,
            aboveThreshold: ModelPricingTierRates(
                inputPerMillion: dec("4"),    // 2x base input
                outputPerMillion: dec("15"),
                cacheReadPerMillion: nil,     // triggers proportional fallback -> 0.20 * (4/2) = 0.40
                cacheWrite5mPerMillion: nil,  // triggers proportional fallback -> 2.50 * (4/2) = 5.00
                cacheWrite1hPerMillion: nil   // triggers 1.6x of 5.00 -> 8.00
            ),
            sourceTier: .modelsDev
        )
        let catalog = PricingCatalog(
            generatedAt: BundledPricingSnapshot.snapshotDate,
            primarySource: .modelsDev,
            entriesByProvider: ["anthropic": ["claude-custom-longctx": customEntry]]
        )

        // Turn 1: totalPrompt == 200_000 (at threshold -> base rates, NOT above)
        let atThreshold = RawUsageTurn(
            conversationID: "c1",
            stepIndex: 1,
            timestamp: BundledPricingSnapshot.snapshotDate,
            rawModelID: "claude-custom-longctx",
            inputTokens: 100_000,
            outputTokens: 50_000,
            thinkingTokens: 30_000, // MUST NOT be double-billed!
            cacheReadTokens: 80_000,
            cacheWriteTokens: 10_000,
            cacheWrite1hTokens: 10_000
        )
        let costAt = UsageAggregator.costForTurn(atThreshold, catalog: catalog)
        #expect(!costAt.usedAboveThresholdRates)
        // input: 0.1M * 2 = 0.20; output: 0.05M * 10 = 0.50; cacheRead: 0.08M * 0.20 = 0.016
        // cacheWrite5m: 0.01M * 2.50 = 0.025; cacheWrite1h: 0.01M * (2.50 * 1.6 = 4.00) = 0.04
        // total = 0.20 + 0.50 + 0.016 + 0.025 + 0.04 = 0.781
        #expect(costAt.inputUSD == dec("0.2"))
        #expect(costAt.outputUSD == dec("0.5"))
        #expect(costAt.cacheReadUSD == dec("0.016"))
        #expect(costAt.cacheWrite5mUSD == dec("0.025"))
        #expect(costAt.cacheWrite1hUSD == dec("0.04"))
        #expect(costAt.totalUSD == dec("0.781"))

        // Turn 2: totalPrompt == 200_001 (> 200_000 -> aboveThreshold rates with proportional & 1.6x fallbacks)
        let aboveThreshold = RawUsageTurn(
            conversationID: "c1",
            stepIndex: 2,
            timestamp: BundledPricingSnapshot.snapshotDate,
            rawModelID: "claude-custom-longctx",
            inputTokens: 100_001,
            outputTokens: 50_000,
            thinkingTokens: 20_000,
            cacheReadTokens: 80_000,
            cacheWriteTokens: 10_000,
            cacheWrite1hTokens: 10_000
        )
        let costAbove = UsageAggregator.costForTurn(aboveThreshold, catalog: catalog)
        #expect(costAbove.usedAboveThresholdRates)
        // input: 100001 / 1e6 * 4 = 0.400004
        // output: 0.05M * 15 = 0.75
        // cacheRead: 0.08M * 0.40 = 0.032
        // cacheWrite5m: 0.01M * 5.00 = 0.05
        // cacheWrite1h: 0.01M * 8.00 = 0.08
        // total = 1.312004
        #expect(costAbove.inputUSD == dec("0.400004"))
        #expect(costAbove.outputUSD == dec("0.75"))
        #expect(costAbove.cacheReadUSD == dec("0.032"))
        #expect(costAbove.cacheWrite5mUSD == dec("0.05"))
        #expect(costAbove.cacheWrite1hUSD == dec("0.08"))
        #expect(costAbove.totalUSD == dec("1.312004"))
    }

    @Test("UsageAggregator cacheHitRate includes Proto3 cold-start 0 for caching families and returns nil for unknown non-caching models")
    func testCacheHitRateSemantics() throws {
        let now = BundledPricingSnapshot.snapshotDate
        let turns: [RawUsageTurn] = [
            // Cold-start Gemini turn (Proto3 omitted cacheRead == 0, hasExplicitCacheFields == false)
            RawUsageTurn(
                conversationID: "c1",
                stepIndex: 1,
                timestamp: now,
                rawModelID: "gemini-4-neon",
                inputTokens: 1_000,
                outputTokens: 100,
                cacheReadTokens: 0,
                hasExplicitCacheFields: false
            ),
            // Warm Gemini turn (same family via Path B variant name -> merges cleanly!)
            RawUsageTurn(
                conversationID: "c1",
                stepIndex: 2,
                timestamp: now,
                rawModelID: "gemini-4-neon-xhigh",
                inputTokens: 1_000,
                outputTokens: 100,
                cacheReadTokens: 2_000,
                hasExplicitCacheFields: true
            ),
            // Unknown non-caching model with zero cache activity -> cacheHitRate MUST be nil
            RawUsageTurn(
                conversationID: "c2",
                stepIndex: 1,
                timestamp: now,
                rawModelID: "custom-local-llm-7b",
                inputTokens: 5_000,
                outputTokens: 200,
                cacheReadTokens: 0,
                hasExplicitCacheFields: false
            )
        ]

        let snapshot = UsageAggregator.aggregate(
            turns: turns,
            catalog: BundledPricingSnapshot.defaultCatalog,
            timeRange: .all,
            now: now,
            calendar: utcCalendar()
        )

        #expect(snapshot.models.count == 2)
        let neon = try #require(snapshot.models.first { $0.canonicalFamilyID == "gemini-4-neon" })
        // Denominator includes cold start: 1000 + (1000 + 2000) = 4000; cacheRead = 2000 => 0.50 exact (NOT 0.667!)
        #expect(neon.cacheHitRate == 0.5)

        let unknown = try #require(snapshot.models.first { $0.canonicalFamilyID == "custom-local-llm-7b" })
        #expect(unknown.cacheHitRate == nil)
        #expect(unknown.costProvenance == .unpriced)
        #expect(unknown.totalCostUSD == nil)

        // Overall cacheHitRate excludes the non-caching custom model -> 2000 / 4000 = 0.5
        #expect(snapshot.overallCacheHitRate == 0.5)
    }

    @Test("UsageAggregator enforces native timing speed thresholds, weighted decode speed, E2E speed, and exact median TTFT")
    func testSpeedAndMedianTTFT() throws {
        let now = BundledPricingSnapshot.snapshotDate
        let turns: [RawUsageTurn] = [
            // Disqualified: hasNativeTiming == false (JSONL)
            RawUsageTurn(
                conversationID: "c1", stepIndex: 1, timestamp: now,
                rawModelID: "gemini-4-neon", inputTokens: 100, outputTokens: 500,
                ttftMs: 999, streamingMs: 1_000, hasNativeTiming: false, source: .transcriptJSONL
            ),
            // Disqualified for speed (output 31 < 32), still counts for TTFT (200ms)
            RawUsageTurn(
                conversationID: "c1", stepIndex: 2, timestamp: now,
                rawModelID: "gemini-4-neon", inputTokens: 100, outputTokens: 31,
                ttftMs: 200, streamingMs: 1_000, hasNativeTiming: true
            ),
            // Disqualified for speed (streamingMs 399 < 400), still counts for TTFT (400ms)
            RawUsageTurn(
                conversationID: "c1", stepIndex: 3, timestamp: now,
                rawModelID: "gemini-4-neon", inputTokens: 100, outputTokens: 100,
                ttftMs: 400, streamingMs: 399, hasNativeTiming: true
            ),
            // Disqualified for speed (2501 tok/s > 2500), still counts for TTFT (600ms)
            RawUsageTurn(
                conversationID: "c1", stepIndex: 4, timestamp: now,
                rawModelID: "gemini-4-neon", inputTokens: 100, outputTokens: 2_501,
                ttftMs: 600, streamingMs: 1_000, hasNativeTiming: true
            ),
            // Qualified #1: output=100, streamingMs=1000 (100 tok/s), ttft=1000ms
            RawUsageTurn(
                conversationID: "c1", stepIndex: 5, timestamp: now,
                rawModelID: "gemini-4-neon", inputTokens: 100, outputTokens: 100,
                ttftMs: 1_000, streamingMs: 1_000, hasNativeTiming: true
            ),
            // Qualified #2: output=900, streamingMs=4000 (225 tok/s), ttft=2000ms
            RawUsageTurn(
                conversationID: "c1", stepIndex: 6, timestamp: now,
                rawModelID: "gemini-4-neon", inputTokens: 100, outputTokens: 900,
                ttftMs: 2_000, streamingMs: 4_000, hasNativeTiming: true
            )
        ]

        let snapshot = UsageAggregator.aggregate(
            turns: turns,
            catalog: BundledPricingSnapshot.defaultCatalog,
            timeRange: .all,
            now: now,
            calendar: utcCalendar()
        )

        let neon = try #require(snapshot.models.first)
        #expect(neon.speedSampleCount == 2)
        // Weighted decode: (100 + 900) / ((1000 + 4000) / 1000) = 1000 / 5.0 = 200.0 tok/s
        // (Whereas unweighted mean would be (100 + 225) / 2 = 162.5)
        #expect(neon.decodeTokensPerSecond == 200.0)
        // Weighted E2E: (100 + 900) / ((1000 + 1000 + 2000 + 4000) / 1000) = 1000 / 8.0 = 125.0 tok/s
        #expect(neon.e2eTokensPerSecond == 125.0)
        // Native TTFT samples: [200, 400, 600, 1000, 2000] -> exact median = 600.0
        #expect(neon.ttftSampleCount == 5)
        #expect(neon.medianTTFTMs == 600.0)
        // Even median helper check: [200, 400, 600, 1000] -> 500.0
        #expect(UsageAggregator.exactMedian(of: [1000, 200, 600, 400]) == 500.0)
    }

    @Test("UsageAggregator deduplicates by TurnKey preferring SQLite over JSONL and drops empty turns")
    func testDeduplicationAndEmptyFiltering() throws {
        let now = BundledPricingSnapshot.snapshotDate
        let turns: [RawUsageTurn] = [
            // Path B JSONL duplicate
            RawUsageTurn(
                conversationID: "conv-1", stepIndex: 0, timestamp: now,
                rawModelID: "gemini-4-neon-xhigh", inputTokens: 1000, outputTokens: 200,
                ttftMs: nil, streamingMs: nil, hasNativeTiming: false, source: .transcriptJSONL
            ),
            // Path A SQLite primary (same TurnKey -> MUST win)
            RawUsageTurn(
                conversationID: "conv-1", stepIndex: 0, timestamp: now,
                rawModelID: "gemini-4-neon", inputTokens: 1000, outputTokens: 200,
                ttftMs: 1_200, streamingMs: 2_000, hasNativeTiming: true, source: .sqliteProtobuf
            ),
            // Empty aborted turn -> MUST be filtered out
            RawUsageTurn(
                conversationID: "conv-1", stepIndex: 1, timestamp: now,
                rawModelID: "gemini-4-neon", inputTokens: 0, outputTokens: 0
            )
        ]

        let snapshot = UsageAggregator.aggregate(
            turns: turns,
            catalog: BundledPricingSnapshot.defaultCatalog,
            timeRange: .all,
            now: now,
            calendar: utcCalendar()
        )
        #expect(snapshot.totalRequests == 1)
        #expect(snapshot.medianTTFTMs == 1_200.0)
        #expect(snapshot.weightedDecodeTokensPerSecond == 100.0)
    }

    @Test("smokeSample is deterministic, non-empty, multi-model, and supports all sort keys")
    func testSmokeSampleAndSorting() {
        let s1 = UsageAggregateSnapshot.smokeSample
        let s2 = UsageAggregateSnapshot.smokeSample
        #expect(s1 == s2)
        #expect(!s1.isEmpty)
        #expect(s1.models.count >= 5)
        #expect(s1.dailyBuckets.count >= 6)
        #expect(s1.totalCostUSD > 0)
        #expect(s1.weightedDecodeTokensPerSecond != nil)
        #expect(s1.medianTTFTMs != nil)

        for key in UsageModelSortKey.allCases {
            let sorted = s1.sortedModels(by: key)
            #expect(sorted.count == s1.models.count)
            // Idempotent sorting
            #expect(UsageAggregator.sortModels(sorted, by: key) == sorted)
        }
    }

    // MARK: - 4. Property-Based Tests (SplitMix64)

    @Test("Property: Aggregation satisfies conservation, non-negativity, permutation invariance, and time-range monotonicity")
    func testAggregationProperties() {
        var rng = SplitMix64(seed: 0x51A7_E001_BEEF_CAFE)
        let catalog = BundledPricingSnapshot.defaultCatalog
        let anchor = Date(timeIntervalSince1970: 1_796_200_000) // ~2026-12-02
        let cal = utcCalendar()
        let modelPool = [
            "gemini-4-neon",
            "gemini-4-neon-xhigh",
            "gemini-4-argon-high",
            "gemini-4-carbon",
            "gemini-4-hydrogen-tiered-high",
            "claude-opus-4-6-thinking",
            "claude-sonnet-4-6",
            "claude-sonnet-4-5",
            "gemini-3.8-flash-tiered",
            "MODEL_OPENAI_GPT_OSS_120B_MEDIUM",
            "gemini-default", // unpriced denylisted
            "unknown-model-xyz" // unpriced unknown
        ]

        for trial in 0..<120 {
            let turnCount = rng.nextInt(in: 1...35)
            var turns: [RawUsageTurn] = []
            turns.reserveCapacity(turnCount)

            for i in 0..<turnCount {
                let daysBack = rng.nextInt(in: 0...45)
                let secondsOffset = rng.nextInt(in: 0...86_399)
                let ts = anchor.addingTimeInterval(-Double(daysBack * 86_400 + secondsOffset))
                let hasNative = rng.nextBool()
                let output = Int64(rng.nextInt(in: 0...4_000))
                let thinking = output > 0 ? Int64(rng.nextInt(in: 0...Int(output))) : 0

                turns.append(
                    RawUsageTurn(
                        conversationID: "conv-\(trial)-\(i / 4)",
                        stepIndex: i % 4,
                        timestamp: ts,
                        rawModelID: rng.pick(from: modelPool),
                        inputTokens: Int64(rng.nextInt(in: 0...250_000)),
                        outputTokens: output,
                        thinkingTokens: thinking,
                        cacheReadTokens: Int64(rng.nextInt(in: 0...200_000)),
                        cacheWriteTokens: Int64(rng.nextInt(in: 0...20_000)),
                        cacheWrite1hTokens: Int64(rng.nextInt(in: 0...5_000)),
                        ttftMs: hasNative ? Int64(rng.nextInt(in: 100...8_000)) : nil,
                        streamingMs: hasNative ? Int64(rng.nextInt(in: 100...30_000)) : nil,
                        hasNativeTiming: hasNative,
                        hasExplicitCacheFields: rng.nextBool(),
                        source: hasNative ? .sqliteProtobuf : .transcriptJSONL
                    )
                )
            }

            let snap24h = UsageAggregator.aggregate(turns: turns, catalog: catalog, timeRange: .day24h, now: anchor, calendar: cal)
            let snap7d = UsageAggregator.aggregate(turns: turns, catalog: catalog, timeRange: .days7, now: anchor, calendar: cal)
            let snap30d = UsageAggregator.aggregate(turns: turns, catalog: catalog, timeRange: .days30, now: anchor, calendar: cal)
            let snapAll = UsageAggregator.aggregate(turns: turns, catalog: catalog, timeRange: .all, now: anchor, calendar: cal)

            // 1. Monotonicity across expanding time windows
            #expect(snap24h.totalRequests <= snap7d.totalRequests)
            #expect(snap7d.totalRequests <= snap30d.totalRequests)
            #expect(snap30d.totalRequests <= snapAll.totalRequests)
            #expect(snap24h.totalTokens <= snap7d.totalTokens)
            #expect(snap7d.totalTokens <= snap30d.totalTokens)
            #expect(snap30d.totalTokens <= snapAll.totalTokens)
            #expect(snap24h.totalCostUSD <= snap7d.totalCostUSD)
            #expect(snap7d.totalCostUSD <= snap30d.totalCostUSD)
            #expect(snap30d.totalCostUSD <= snapAll.totalCostUSD)

            // 2. Conservation & Non-negativity on full snapshot
            let modelTokenSum = snapAll.models.reduce(Int64(0)) { $0 + $1.totalTokens }
            let modelReqSum = snapAll.models.reduce(0) { $0 + $1.requestCount }
            let modelCostSum = snapAll.models.reduce(Decimal(0)) { $0 + ($1.totalCostUSD ?? 0) }
            let dailyTokenSum = snapAll.dailyBuckets.reduce(Int64(0)) { $0 + $1.totalTokens }
            let dailyCostSum = snapAll.dailyBuckets.reduce(Decimal(0)) { $0 + $1.totalCostUSD }

            #expect(modelTokenSum == snapAll.totalTokens)
            #expect(modelReqSum == snapAll.totalRequests)
            #expect(modelCostSum == snapAll.totalCostUSD)
            #expect(dailyTokenSum == snapAll.totalTokens)
            #expect(dailyCostSum == snapAll.totalCostUSD)
            #expect(snapAll.pricedRequests + snapAll.unpricedRequests == snapAll.totalRequests)
            #expect(snapAll.totalCostUSD >= 0)

            if let hit = snapAll.overallCacheHitRate {
                #expect(hit >= 0.0 && hit <= 1.0)
            }
            if let decodeTPS = snapAll.weightedDecodeTokensPerSecond {
                #expect(decodeTPS > 0.0 && decodeTPS <= UsageAggregator.maximumPlausibleStepTokensPerSecond)
            }

            // Daily buckets strictly chronological
            for idx in 1..<snapAll.dailyBuckets.count {
                #expect(snapAll.dailyBuckets[idx - 1].dayKey < snapAll.dailyBuckets[idx].dayKey)
            }

            // 3. Permutation invariance: deterministic shuffle must produce bit-identical snapshot
            var shuffled = turns
            for i in stride(from: shuffled.count - 1, through: 1, by: -1) {
                let j = rng.nextInt(in: 0...i)
                shuffled.swapAt(i, j)
            }
            let snapShuffled = UsageAggregator.aggregate(turns: shuffled, catalog: catalog, timeRange: .all, now: anchor, calendar: cal)
            #expect(snapShuffled == snapAll, "Permutation invariance violated on trial \(trial)")
        }
    }

    @Test("Regression [Carbon MEDIUM-3]: extreme Int64.max token counts clamp safely and saturate without SIGTRAP overflow")
    func testExtremeTokenCountsClampAndSaturateWithoutOverflow() throws {
        let now = Date(timeIntervalSince1970: 1_796_126_400)
        let cap = UsageTokenLimits.maxTokensPerField

        // 1. RawUsageTurn.init clamps every field to maxTokensPerField (1_000_000_000_000).
        let extremeTurn1 = RawUsageTurn(
            conversationID: "extreme-1",
            stepIndex: 1,
            timestamp: now.addingTimeInterval(-60),
            rawModelID: "gemini-4-neon",
            inputTokens: Int64.max,
            outputTokens: Int64.max,
            thinkingTokens: Int64.max,
            cacheReadTokens: Int64.max,
            cacheWriteTokens: Int64.max,
            cacheWrite1hTokens: Int64.max,
            ttftMs: Int64.max,
            streamingMs: Int64.max,
            hasNativeTiming: true,
            hasExplicitCacheFields: true
        )
        #expect(extremeTurn1.inputTokens == cap)
        #expect(extremeTurn1.outputTokens == cap)
        #expect(extremeTurn1.thinkingTokens == cap)
        #expect(extremeTurn1.cacheReadTokens == cap)
        #expect(extremeTurn1.cacheWriteTokens == cap)
        #expect(extremeTurn1.cacheWrite1hTokens == cap)
        #expect(extremeTurn1.totalPromptTokens == cap * 4)
        #expect(extremeTurn1.totalTokens == cap * 5)

        // 2. Corrupted JSON-decoded turn with raw Int64.max bypassing RawUsageTurn.init MUST ALSO not trap!
        let corruptJSON = Data(
            """
            {
              "conversationID": "extreme-json",
              "stepIndex": 2,
              "timestamp": 1796126300,
              "rawModelID": "gemini-4-neon",
              "inputTokens": 9223372036854775807,
              "outputTokens": 9223372036854775807,
              "thinkingTokens": 9223372036854775807,
              "cacheReadTokens": 9223372036854775807,
              "cacheWriteTokens": 9223372036854775807,
              "cacheWrite1hTokens": 9223372036854775807,
              "ttftMs": 9223372036854775807,
              "streamingMs": 9223372036854775807,
              "hasNativeTiming": true,
              "hasExplicitCacheFields": true,
              "source": "sqliteProtobuf"
            }
            """.utf8
        )
        let decodedCorrupt = try JSONDecoder().decode(RawUsageTurn.self, from: corruptJSON)
        #expect(decodedCorrupt.totalPromptTokens == cap * 4)
        #expect(decodedCorrupt.totalTokens == cap * 5)

        let snap = UsageAggregator.aggregate(
            turns: [extremeTurn1, decodedCorrupt],
            catalog: BundledPricingSnapshot.defaultCatalog,
            timeRange: .all,
            now: now,
            calendar: utcCalendar()
        )
        #expect(snap.totalRequests == 2)
        #expect(snap.totalInputTokens == cap * 2)
        #expect(snap.totalTokens == cap * 10)
        #expect(snap.models.count == 1)
        #expect(snap.models[0].totalTokens == cap * 10)
        #expect(snap.totalCostUSD > 0)

        // 3. Direct saturatingAdd & exactMedian saturation checks at Int64.max boundary.
        #expect(UsageTokenLimits.saturatingAdd(Int64.max, 1) == Int64.max)
        #expect(UsageTokenLimits.saturatingAdd(Int64.max, Int64.max) == Int64.max)
        #expect(UsageTokenLimits.saturatingAdd(Int64.min, -1) == Int64.min)
        let medianMax = UsageAggregator.exactMedian(of: [Int64.max, Int64.max])
        #expect(medianMax != nil && medianMax!.isFinite)

        let hugeSummary = ModelUsageSummary(
            canonicalFamilyID: "gemini-4-neon",
            displayName: "Gemini 4 Neon",
            providerID: "google",
            requestCount: 2,
            inputTokens: Int64.max,
            outputTokens: Int64.max,
            thinkingTokens: Int64.max,
            cacheReadTokens: Int64.max,
            cacheWrite5mTokens: Int64.max,
            cacheWrite1hTokens: Int64.max,
            cacheHitRate: 0.5,
            decodeTokensPerSecond: nil,
            e2eTokensPerSecond: nil,
            medianTTFTMs: nil,
            speedSampleCount: 0,
            ttftSampleCount: 0,
            totalCostUSD: 0,
            pricedRequestCount: 2,
            unpricedRequestCount: 0,
            costProvenance: .priced(.bundled)
        )
        #expect(hugeSummary.cacheWriteTokens == Int64.max)
        #expect(hugeSummary.totalPromptTokens == Int64.max)
        #expect(hugeSummary.totalTokens == Int64.max)
    }
}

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

    // MARK: - Per-Request Telemetry, Speed Exclusion, Dynamic Antigravity Models, Refresh Interval & 20k Perf Gate

    @Test("Per-request telemetry preserves exact token/cost conservation, Decode/E2E tok/s, honest speed exclusions, and dynamic Antigravity model labels")
    func testPerRequestTelemetryConservationAndDynamicModels() throws {
        let now = Date(timeIntervalSince1970: 1_796_200_000) // 2026-12-02
        let turns: [RawUsageTurn] = [
            // 1. Standard native-timing request (SQLite WAL)
            RawUsageTurn(
                conversationID: "conv-a",
                stepIndex: 1,
                timestamp: now.addingTimeInterval(-300),
                rawModelID: "gemini-4-neon-xhigh",
                displayLabel: "Gemini 4 Neon (XHigh)",
                inputTokens: 10_000,
                outputTokens: 1_000,
                thinkingTokens: 400,
                cacheReadTokens: 90_000,
                cacheWriteTokens: 0,
                ttftMs: 1_000,
                streamingMs: 10_000,
                hasNativeTiming: true,
                hasExplicitCacheFields: true,
                source: .sqliteProtobuf,
                responseID: "resp-1"
            ),
            // 2. Short output (< 32 tokens) -> excluded with .tooFewOutputTokens
            RawUsageTurn(
                conversationID: "conv-a",
                stepIndex: 2,
                timestamp: now.addingTimeInterval(-200),
                rawModelID: "gemini-4-neon-xhigh",
                displayLabel: "Gemini 4 Neon (XHigh)",
                inputTokens: 5_000,
                outputTokens: 18,
                cacheReadTokens: 45_000,
                ttftMs: 800,
                streamingMs: 1_200,
                hasNativeTiming: true,
                hasExplicitCacheFields: true,
                source: .sqliteProtobuf
            ),
            // 3. Too-short streaming (< 400ms) -> excluded with .tooShortStreamingDuration
            RawUsageTurn(
                conversationID: "conv-a",
                stepIndex: 3,
                timestamp: now.addingTimeInterval(-150),
                rawModelID: "gemini-4-hydrogen-tiered-high",
                displayLabel: "Gemini 4 Hydrogen (High)",
                inputTokens: 3_000,
                outputTokens: 64,
                cacheReadTokens: 12_000,
                ttftMs: 420,
                streamingMs: 250,
                hasNativeTiming: true,
                hasExplicitCacheFields: true,
                source: .sqliteProtobuf
            ),
            // 4. Implausible burst spike (> 2500 tok/s) -> excluded with .implausibleBurstSpike
            RawUsageTurn(
                conversationID: "conv-a",
                stepIndex: 4,
                timestamp: now.addingTimeInterval(-100),
                rawModelID: "gemini-4-hydrogen-tiered-high",
                displayLabel: "Gemini 4 Hydrogen (High)",
                inputTokens: 2_000,
                outputTokens: 5_000,
                cacheReadTokens: 0,
                ttftMs: 500,
                streamingMs: 500,
                hasNativeTiming: true,
                hasExplicitCacheFields: true,
                source: .sqliteProtobuf
            ),
            // 5. JSONL fallback without native timing + brand-new uncatalogued Antigravity model (zero hardcoding!)
            RawUsageTurn(
                conversationID: "conv-future",
                stepIndex: 1,
                timestamp: now.addingTimeInterval(-50),
                rawModelID: "gemini-5-aurora-preview",
                displayLabel: "Gemini 5 Aurora (Preview)",
                inputTokens: 8_000,
                outputTokens: 500,
                cacheReadTokens: 24_000,
                ttftMs: nil,
                streamingMs: nil,
                hasNativeTiming: false,
                hasExplicitCacheFields: true,
                source: .transcriptJSONL
            )
        ]

        let snap = UsageAggregator.aggregate(
            turns: turns,
            catalog: BundledPricingSnapshot.defaultCatalog,
            timeRange: .day24h,
            now: now,
            calendar: utcCalendar()
        )

        #expect(snap.requests.count == 5)
        // Strict token & cost conservation between aggregate snapshot and sum of per-request records
        let sumTokens = snap.requests.reduce(Int64(0)) { $0 + $1.totalTokens }
        let sumCost = snap.requests.reduce(Decimal(0)) { $0 + ($1.totalCostUSD ?? 0) }
        #expect(sumTokens == snap.totalTokens)
        #expect(sumCost == snap.totalCostUSD)

        // Default order is newest timestamp first
        #expect(snap.requests[0].turnKey == TurnKey(conversationID: "conv-future", stepIndex: 1))
        #expect(snap.requests[4].turnKey == TurnKey(conversationID: "conv-a", stepIndex: 1))

        // Dynamic future Antigravity model preserves its native displayLabel without hardcoding
        let futureReq = snap.requests[0]
        #expect(futureReq.displayName == "Gemini 5 Aurora (Preview)")
        #expect(futureReq.decodeTokensPerSecond == nil)
        #expect(futureReq.speedExclusionReason == .noNativeTiming)
        #expect(!futureReq.isPriced)

        // Exact Decode & E2E speed math on valid native-timing request
        let validReq = snap.requests[4]
        #expect(validReq.decodeTokensPerSecond == 100.0) // 1000 / 10.0s
        let expectedE2E = 1000.0 / 11.0
        #expect(abs((validReq.e2eTokensPerSecond ?? 0) - expectedE2E) < 1e-9)
        #expect(validReq.totalDurationMs == 11_000)
        #expect(validReq.speedExclusionReason == nil)
        #expect(validReq.responseID == "resp-1")
        #expect(abs((validReq.cacheHitRate ?? 0) - 0.9) < 1e-9)

        // Remaining 3 honest speed exclusion reasons
        #expect(snap.requests[3].speedExclusionReason == .tooFewOutputTokens)
        #expect(snap.requests[2].speedExclusionReason == .tooShortStreamingDuration)
        #expect(snap.requests[1].speedExclusionReason == .implausibleBurstSpike)

        // Filter by model & timedOnly + deterministic sort checks
        let timedOnly = UsageAggregator.filterAndSortRequests(
            snap.requests,
            timingFilter: .timedOnly,
            sortKey: .decodeSpeedDescending
        )
        #expect(timedOnly.count == 1)
        #expect(timedOnly[0].turnKey == validReq.turnKey)

        let speedSorted = UsageAggregator.filterAndSortRequests(
            snap.requests,
            sortKey: .decodeSpeedDescending
        )
        #expect(speedSorted[0].turnKey == validReq.turnKey) // non-nil always precedes nil

        let futureOnly = UsageAggregator.filterAndSortRequests(
            snap.requests,
            modelFamilyID: futureReq.canonicalFamilyID
        )
        #expect(futureOnly.count == 1)
        #expect(futureOnly[0].turnKey == futureReq.turnKey)
    }

    @Test("UsageRefreshInterval Codable round-trip and legacy preferences.json backward compatibility")
    func testUsageRefreshIntervalPreferencesCompatibility() throws {
        // 1. Legacy preferences JSON lacking `usageRefreshInterval` defaults safely to `.seconds60`
        let legacyJSON = Data(#"{"appearance":"dark","palette":"glacier","language":"zh-Hans"}"#.utf8)
        let decodedLegacy = try JSONDecoder().decode(AppPreferences.self, from: legacyJSON)
        #expect(decodedLegacy.usageRefreshInterval == .seconds60)

        // 2. Unknown future interval value degrades safely to `.seconds60`
        let unknownJSON = Data(#"{"usageRefreshInterval":"seconds999"}"#.utf8)
        let decodedUnknown = try JSONDecoder().decode(AppPreferences.self, from: unknownJSON)
        #expect(decodedUnknown.usageRefreshInterval == .seconds60)

        // 3. Round-trip all valid intervals
        for interval in UsageRefreshInterval.allCases {
            var prefs = AppPreferences()
            prefs.usageRefreshInterval = interval
            let encoded = try JSONEncoder().encode(prefs)
            let roundTripped = try JSONDecoder().decode(AppPreferences.self, from: encoded)
            #expect(roundTripped.usageRefreshInterval == interval)
        }
        #expect(UsageRefreshInterval.off.intervalSeconds == nil)
        #expect(UsageRefreshInterval.seconds5.intervalSeconds == 5)
        #expect(UsageRefreshInterval.seconds10.intervalSeconds == 10)
        #expect(UsageRefreshInterval.seconds30.intervalSeconds == 30)
        #expect(UsageRefreshInterval.seconds60.intervalSeconds == 60)
    }

    @Test("Performance gate: 20,000 RawUsageTurns aggregate, filter, and sort within strict budget")
    func testTwentyThousandRequestsPerformanceGate() {
        let now = Date(timeIntervalSince1970: 1_796_200_000)
        let models: [(String, String)] = [
            ("gemini-4-neon-xhigh", "Gemini 4 Neon (XHigh)"),
            ("claude-opus-4-6-thinking", "Claude Opus 4.6 (Thinking)"),
            ("gemini-4-argon-high", "Gemini 4 Argon (High)"),
            ("claude-sonnet-4-6", "Claude Sonnet 4.6"),
            ("gemini-4-hydrogen-tiered-high", "Gemini 4 Hydrogen (High)"),
            ("gemini-5-dynamic-preview", "Gemini 5 Dynamic")
        ]

        var turns: [RawUsageTurn] = []
        turns.reserveCapacity(20_000)
        for i in 0..<20_000 {
            let m = models[i % models.count]
            let isJSONL = (i % 13 == 0)
            turns.append(
                RawUsageTurn(
                    conversationID: "perf-conv-\(i / 40)",
                    stepIndex: (i % 40) + 1,
                    timestamp: now.addingTimeInterval(-Double(i * 45)),
                    rawModelID: m.0,
                    displayLabel: m.1,
                    inputTokens: Int64(2_000 + (i % 15_000)),
                    outputTokens: Int64(i % 17 == 0 ? 16 : 320 + (i % 2_400)),
                    thinkingTokens: Int64(120 + (i % 600)),
                    cacheReadTokens: Int64(30_000 + (i % 180_000)),
                    cacheWriteTokens: Int64(i % 3 == 0 ? 4_000 : 0),
                    ttftMs: isJSONL ? nil : Int64(600 + (i % 1_800)),
                    streamingMs: isJSONL ? nil : Int64(2_000 + (i % 22_000)),
                    hasNativeTiming: !isJSONL,
                    hasExplicitCacheFields: true,
                    source: isJSONL ? .transcriptJSONL : .sqliteProtobuf
                )
            )
        }

        let clock = ContinuousClock()
        var snapshot = UsageAggregateSnapshot.empty()
        let aggDuration = clock.measure {
            snapshot = UsageAggregator.aggregate(
                turns: turns,
                catalog: BundledPricingSnapshot.defaultCatalog,
                timeRange: .all,
                now: now,
                calendar: utcCalendar()
            )
        }

        var sortedBySpeed: [UsageRequestRecord] = []
        let filterSortDuration = clock.measure {
            sortedBySpeed = UsageAggregator.filterAndSortRequests(
                snapshot.requests,
                modelFamilyID: "gemini-4-neon",
                timingFilter: .timedOnly,
                sortKey: .decodeSpeedDescending
            )
        }

        #expect(snapshot.totalRequests == 20_000)
        #expect(snapshot.requests.count == 20_000)
        #expect(!sortedBySpeed.isEmpty)
        #expect((sortedBySpeed.first?.decodeTokensPerSecond ?? 0) >= (sortedBySpeed.last?.decodeTokensPerSecond ?? 0))
        // Generous Debug-mode ceilings that catch any O(N^2) or unmemoized regex regression
        #expect(aggDuration < .seconds(3), "20k aggregation took \(aggDuration), expected < 3s in Debug")
        #expect(filterSortDuration < .milliseconds(500), "20k filter+sort took \(filterSortDuration), expected < 500ms in Debug")

        // Verify UsagePreparedIndex single-pass 4-range precomputation & O(1) switching on 20,000 turns
        var bundle = UsageTimeRangeSnapshotBundle(
            referenceDate: now,
            day24h: .empty(timeRange: .day24h),
            days7: .empty(timeRange: .days7),
            days30: .empty(timeRange: .days30),
            all: .empty(timeRange: .all)
        )
        let indexBuildDuration = clock.measure {
            let index = UsageAggregator.prepareIndex(
                turns: turns,
                catalog: BundledPricingSnapshot.defaultCatalog,
                calendar: utcCalendar(),
                assumeDeduplicated: true
            )
            bundle = index.aggregateAllRanges(now: now)
        }
        #expect(bundle.all == snapshot)
        #expect(bundle.day24h.totalRequests <= bundle.days7.totalRequests)
        #expect(bundle.days7.totalRequests <= bundle.days30.totalRequests)
        #expect(bundle.days30.totalRequests <= bundle.all.totalRequests)
        #expect(indexBuildDuration < .seconds(3), "20k prepared index + 4-range bundle took \(indexBuildDuration)")

        // Verify 20,000-record costDescending & timedOnly sort performance gate
        var sortedByCost: [UsageRequestRecord] = []
        let costSortDuration = clock.measure {
            sortedByCost = UsageAggregator.filterAndSortRequests(
                snapshot.requests,
                modelFamilyID: nil,
                timingFilter: .all,
                sortKey: .costDescending
            )
        }
        #expect(sortedByCost.count == 20_000)
        #expect(costSortDuration < .milliseconds(500), "20k costDescending sort took \(costSortDuration), expected < 500ms in Debug")

        // Simulate 100 rapid 24H/7D/30D/All switches from precomputed bundle + O(log N) boundary count checks
        var switchChecksum = 0
        let switchDuration = clock.measure {
            let ranges = UsageTimeRange.allCases
            for i in 0..<100 {
                let s = bundle[ranges[i % ranges.count]]
                switchChecksum &+= s.totalRequests
            }
        }
        #expect(switchChecksum > 0)
        #expect(switchDuration < .milliseconds(20), "100 precomputed range switches took \(switchDuration), expected < 20ms")
    }

    @Test("Property: UsagePreparedIndex.aggregateAllRanges matches UsageAggregator.aggregate bit-for-bit across all 4 ranges, nil/future/boundary timestamps, and DST transitions")
    func testPreparedIndexMatchesAggregateBitForBit() throws {
        var rng = SplitMix64(seed: 0xABCD_EF01_2345_6789)
        let catalog = BundledPricingSnapshot.defaultCatalog

        // Include DST-observing calendar (America/Los_Angeles around 2026-11-01 fall-back & 2026-03-08 spring-forward)
        var dstCalendar = Calendar(identifier: .gregorian)
        dstCalendar.timeZone = try #require(TimeZone(identifier: "America/Los_Angeles"))
        let calendars: [Calendar] = [utcCalendar(), dstCalendar]
        let anchors: [Date] = [
            Date(timeIntervalSince1970: 1_796_200_000), // 2026-12-02
            Date(timeIntervalSince1970: 1_793_620_800)  // 2026-11-02 (spans Nov 1 DST fall-back)
        ]

        let modelPool = [
            "gemini-4-neon",
            "gemini-4-argon-high",
            "claude-opus-4-6-thinking",
            "claude-sonnet-4-5",
            "gemini-3.8-flash-tiered",
            "gemini-default",
            "custom-uncatalogued-v2"
        ]

        for trial in 0..<80 {
            let cal = calendars[trial % calendars.count]
            let anchor = anchors[trial % anchors.count]
            let turnCount = rng.nextInt(in: 0...45)
            var turns: [RawUsageTurn] = []
            turns.reserveCapacity(turnCount + 6)

            // Inject boundary edge cases: exact cutoffs, future timestamp, nil timestamp, empty turn, duplicate TurnKey
            if trial % 4 == 0 {
                let c24 = try #require(UsageTimeRange.day24h.cutoffDate(relativeTo: anchor))
                let c7 = try #require(UsageTimeRange.days7.cutoffDate(relativeTo: anchor))
                let c30 = try #require(UsageTimeRange.days30.cutoffDate(relativeTo: anchor))
                turns.append(RawUsageTurn(conversationID: "edge", stepIndex: 1, timestamp: c24, rawModelID: "gemini-4-neon", inputTokens: 1_000, outputTokens: 200))
                turns.append(RawUsageTurn(conversationID: "edge", stepIndex: 2, timestamp: c24.addingTimeInterval(-1), rawModelID: "gemini-4-neon", inputTokens: 1_000, outputTokens: 200))
                turns.append(RawUsageTurn(conversationID: "edge", stepIndex: 3, timestamp: c7, rawModelID: "claude-opus-4-6", inputTokens: 2_000, outputTokens: 300))
                turns.append(RawUsageTurn(conversationID: "edge", stepIndex: 4, timestamp: c30, rawModelID: "gemini-4-argon", inputTokens: 3_000, outputTokens: 400))
                turns.append(RawUsageTurn(conversationID: "edge", stepIndex: 5, timestamp: anchor.addingTimeInterval(3_600), rawModelID: "gemini-4-neon", inputTokens: 500, outputTokens: 100))
                turns.append(RawUsageTurn(conversationID: "edge", stepIndex: 6, timestamp: nil, rawModelID: "gemini-4-neon", inputTokens: 700, outputTokens: 150))
                turns.append(RawUsageTurn(conversationID: "edge", stepIndex: 7, timestamp: anchor, rawModelID: "gemini-4-neon", inputTokens: 0, outputTokens: 0))
            }

            for i in 0..<turnCount {
                let kind = rng.nextInt(in: 0...19)
                let ts: Date? = if kind == 0 {
                    nil
                } else if kind == 1 {
                    anchor.addingTimeInterval(Double(rng.nextInt(in: 60...7_200)))
                } else {
                    anchor.addingTimeInterval(-Double(rng.nextInt(in: 0...(40 * 86_400))))
                }
                let hasNative = rng.nextBool()
                let output = Int64(rng.nextInt(in: 0...3_000))
                turns.append(
                    RawUsageTurn(
                        conversationID: "c-\(trial)-\(i / 5)",
                        stepIndex: i % 5,
                        timestamp: ts,
                        rawModelID: rng.pick(from: modelPool),
                        inputTokens: Int64(rng.nextInt(in: 0...250_000)),
                        outputTokens: output,
                        thinkingTokens: output > 0 ? Int64(rng.nextInt(in: 0...Int(output))) : 0,
                        cacheReadTokens: Int64(rng.nextInt(in: 0...150_000)),
                        cacheWriteTokens: Int64(rng.nextInt(in: 0...15_000)),
                        cacheWrite1hTokens: Int64(rng.nextInt(in: 0...5_000)),
                        ttftMs: hasNative ? Int64(rng.nextInt(in: 50...5_000)) : nil,
                        streamingMs: hasNative ? Int64(rng.nextInt(in: 50...20_000)) : nil,
                        hasNativeTiming: hasNative,
                        hasExplicitCacheFields: rng.nextBool(),
                        source: hasNative ? .sqliteProtobuf : .transcriptJSONL
                    )
                )
            }

            let index = UsageAggregator.prepareIndex(
                turns: turns,
                catalog: catalog,
                calendar: cal,
                assumeDeduplicated: false
            )
            let bundle = index.aggregateAllRanges(now: anchor)

            // Also verify `assumeDeduplicated: true` on explicitly deduplicated turns produces identical results
            let dedupTurns = UsageAggregator.deduplicateTurns(turns)
            let dedupIndex = UsageAggregator.prepareIndex(
                turns: dedupTurns,
                catalog: catalog,
                calendar: cal,
                assumeDeduplicated: true
            )
            let dedupBundle = dedupIndex.aggregateAllRanges(now: anchor)
            #expect(dedupBundle == bundle)

            for range in UsageTimeRange.allCases {
                let direct = UsageAggregator.aggregate(
                    turns: turns,
                    catalog: catalog,
                    timeRange: range,
                    now: anchor,
                    calendar: cal
                )
                let single = index.aggregate(timeRange: range, now: anchor)
                let fromBundle = bundle[range]
                #expect(fromBundle == direct, "Bundle mismatch for \(range) on trial \(trial)")
                #expect(single == direct, "Single-range index mismatch for \(range) on trial \(trial)")

                // Verify O(1) prefix window membership lookup matches snapshot.requests exactly
                let expectedKeys = Set(direct.requests.map(\.turnKey))
                let windowCount = index.windowCount(for: range, now: anchor)
                #expect(windowCount == direct.requests.count)
                #expect(bundle.windowCounts[range] == windowCount)
                #expect(index.windowCounts(now: anchor)[range] == windowCount)
                for rec in index.records {
                    let found = index.record(for: rec.turnKey, inWindowCount: windowCount)
                    if expectedKeys.contains(rec.turnKey) {
                        #expect(found == rec)
                    } else {
                        #expect(found == nil)
                    }
                }
            }
        }
    }

    @Test("Property: O(N) 3-way quickselect exactMedian matches reference full-sort median across 200 random & adversarial trials")
    func testExactMedianMatchesFullSortAcrossRandomAndAdversarialInputs() {
        var rng = SplitMix64(seed: 0x1234_5678_9ABC_DEF0)

        func referenceMedian(_ values: [Int64]) -> Double? {
            guard !values.isEmpty else { return nil }
            let sorted = values.sorted()
            let n = sorted.count
            if n % 2 == 1 {
                return Double(sorted[n / 2])
            }
            return (Double(sorted[(n / 2) - 1]) + Double(sorted[n / 2])) / 2.0
        }

        // Deterministic adversarial vectors: empty, tiny, all-equal, sorted, reverse-sorted, extremes
        let adversarial: [[Int64]] = [
            [],
            [42],
            [10, 20],
            [20, 10],
            Array(repeating: 777, count: 64),
            Array(repeating: 777, count: 65),
            Array(0..<100).map(Int64.init),
            Array(0..<100).reversed().map(Int64.init),
            Array(repeating: Int64.max, count: 40) + Array(repeating: Int64.min, count: 40),
            (0..<128).map { Int64($0 % 3) }
        ]
        for samples in adversarial {
            #expect(UsageAggregator.exactMedian(of: samples) == referenceMedian(samples))
        }

        for trial in 0..<200 {
            let count = rng.nextInt(in: 1...180)
            let rangeMax = (trial % 4 == 0) ? 5 : 100_000
            var samples: [Int64] = []
            samples.reserveCapacity(count)
            for _ in 0..<count {
                samples.append(Int64(rng.nextInt(in: 0...rangeMax)))
            }
            let actual = UsageAggregator.exactMedian(of: samples)
            let expected = referenceMedian(samples)
            #expect(actual == expected, "Median mismatch on trial \(trial) (count=\(count))")
        }
    }

    @Test("Property: optimized index-key sortRequests & filterAndSortRequests match exact reference ordering across all 5 sort keys and high-precision Decimals")
    func testSortRequestsMatchesExactReferenceAcrossAllKeysAndDecimalPrecision() {
        var rng = SplitMix64(seed: 0xFEED_FACE_CAFE_BABE)
        let anchor = Date(timeIntervalSince1970: 1_796_200_000)

        let trickyDecimals: [Decimal?] = [
            nil,
            Decimal(0),
            Decimal(string: "1.0000000000000001")!,
            Decimal(string: "1.0000000000000002")!,
            Decimal(string: "0.0000000001")!,
            Decimal(string: "0.0000000002")!,
            Decimal(string: "12.345678")!
        ]

        var records: [UsageRequestRecord] = []
        records.reserveCapacity(120)
        for i in 0..<120 {
            let cost = trickyDecimals[rng.nextInt(in: 0...(trickyDecimals.count - 1))]
            let speed: Double? = rng.nextBool() ? Double(rng.nextInt(in: 10...200)) + 0.25 : nil
            let cache: Double? = rng.nextBool() ? Double(rng.nextInt(in: 0...100)) / 100.0 : nil
            let ts: Date? = (i % 9 == 0) ? nil : anchor.addingTimeInterval(-Double(rng.nextInt(in: 0...50) * 60))
            let family = (i % 3 == 0) ? "gemini-4-neon" : ((i % 3 == 1) ? "claude-opus-4-6" : "gemini-4-argon")
            let breakdown = TurnCostBreakdown(
                totalUSD: cost,
                inputUSD: cost ?? 0,
                outputUSD: 0,
                cacheReadUSD: 0,
                cacheWrite5mUSD: 0,
                cacheWrite1hUSD: 0,
                usedAboveThresholdRates: false,
                provenance: cost == nil ? .unpriced : .priced(.bundled)
            )
            records.append(
                UsageRequestRecord(
                    turnKey: TurnKey(conversationID: "conv-\(i % 17)", stepIndex: i),
                    timestamp: ts,
                    canonicalFamilyID: family,
                    displayName: family,
                    rawModelID: family,
                    inputTokens: Int64(rng.nextInt(in: 100...50_000)),
                    outputTokens: Int64(rng.nextInt(in: 10...2_000)),
                    thinkingTokens: nil,
                    cacheReadTokens: 0,
                    cacheWrite5mTokens: 0,
                    cacheWrite1hTokens: 0,
                    totalPromptTokens: 1_000,
                    totalTokens: Int64(rng.nextInt(in: 1...20)) * 100,
                    cacheHitRate: cache,
                    ttftMs: speed == nil ? nil : 500,
                    streamingMs: speed == nil ? nil : 2_000,
                    totalDurationMs: speed == nil ? nil : 2_500,
                    decodeTokensPerSecond: speed,
                    e2eTokensPerSecond: speed,
                    speedExclusionReason: speed == nil ? .noNativeTiming : nil,
                    costBreakdown: breakdown,
                    source: .sqliteProtobuf,
                    responseID: nil
                )
            )
        }

        func optDesc<T: Comparable>(_ l: T?, _ r: T?) -> Bool? {
            switch (l, r) {
            case (.some(let a), .some(let b)): return a == b ? nil : a > b
            case (.some, .none): return true
            case (.none, .some): return false
            case (.none, .none): return nil
            }
        }

        func optAsc<T: Comparable>(_ l: T?, _ r: T?) -> Bool? {
            switch (l, r) {
            case (.some(let a), .some(let b)): return a == b ? nil : a < b
            case (.some, .none): return true
            case (.none, .some): return false
            case (.none, .none): return nil
            }
        }

        func referenceSort(_ input: [UsageRequestRecord], by key: UsageRequestSortKey) -> [UsageRequestRecord] {
            input.sorted { lhs, rhs in
                switch key {
                case .timeDescending:
                    if let c = optDesc(lhs.timestamp, rhs.timestamp) { return c }
                    return lhs.turnKey > rhs.turnKey
                case .decodeSpeedDescending:
                    if let c = optDesc(lhs.decodeTokensPerSecond, rhs.decodeTokensPerSecond) { return c }
                    if let c = optDesc(lhs.timestamp, rhs.timestamp) { return c }
                    return lhs.turnKey > rhs.turnKey
                case .estimatedSpeedDescending:
                    if let c = optDesc(lhs.estimatedTokensPerSecond, rhs.estimatedTokensPerSecond) { return c }
                    if let c = optDesc(lhs.timestamp, rhs.timestamp) { return c }
                    return lhs.turnKey > rhs.turnKey
                case .cacheHitRateDescending:
                    if let c = optDesc(lhs.cacheHitRate, rhs.cacheHitRate) { return c }
                    if let c = optDesc(lhs.timestamp, rhs.timestamp) { return c }
                    return lhs.turnKey > rhs.turnKey
                case .tokensDescending:
                    if lhs.totalTokens != rhs.totalTokens { return lhs.totalTokens > rhs.totalTokens }
                    if let c = optDesc(lhs.timestamp, rhs.timestamp) { return c }
                    return lhs.turnKey > rhs.turnKey
                case .costDescending:
                    if let c = optDesc(lhs.totalCostUSD, rhs.totalCostUSD) { return c }
                    if lhs.totalTokens != rhs.totalTokens { return lhs.totalTokens > rhs.totalTokens }
                    if let c = optDesc(lhs.timestamp, rhs.timestamp) { return c }
                    return lhs.turnKey > rhs.turnKey
                case .ttftAscending:
                    if let c = optAsc(lhs.ttftMs, rhs.ttftMs) { return c }
                    if let c = optDesc(lhs.timestamp, rhs.timestamp) { return c }
                    return lhs.turnKey > rhs.turnKey
                case .durationDescending:
                    if let c = optDesc(lhs.totalDurationMs, rhs.totalDurationMs) { return c }
                    if let c = optDesc(lhs.timestamp, rhs.timestamp) { return c }
                    return lhs.turnKey > rhs.turnKey
                }
            }
        }

        let modelFilters: [String?] = [nil, "gemini-4-neon", "claude-opus-4-6"]
        let timingFilters: [UsageRequestTimingFilter] = [.all, .timedOnly]

        for sortKey in UsageRequestSortKey.allCases {
            let actualAll = UsageAggregator.sortRequests(records, by: sortKey)
            let expectedAll = referenceSort(records, by: sortKey)
            #expect(actualAll.map(\.turnKey) == expectedAll.map(\.turnKey), "sortRequests mismatch for \(sortKey)")

            for mf in modelFilters {
                for tf in timingFilters {
                    let preFiltered = records.filter { rec in
                        if let mf, rec.canonicalFamilyID != mf { return false }
                        if tf == .timedOnly && rec.decodeTokensPerSecond == nil { return false }
                        return true
                    }
                    let expected = referenceSort(preFiltered, by: sortKey)
                    let actual = UsageAggregator.filterAndSortRequests(
                        records,
                        modelFamilyID: mf,
                        timingFilter: tf,
                        sortKey: sortKey,
                        assumePreSortedByTimeDescending: false
                    )
                    #expect(actual.map(\.turnKey) == expected.map(\.turnKey), "filterAndSort mismatch for \(sortKey)/\(String(describing: mf))/\(tf)")
                }
            }
        }
    }

    @Test("Targeted partial reslice (resliceChangedRanges) matches direct aggregate across 24H/7D/30D/All, empty 24H drain, simultaneous multi-cutoff drift, and backward clock jumps")
    func testResliceChangedRangesExactEquivalenceAndTargeted24HWork() throws {
        let catalog = BundledPricingSnapshot.defaultCatalog
        let cal = utcCalendar()
        let t0 = Date(timeIntervalSince1970: 1_796_200_000)

        func snapshotMetricsEqual(_ lhs: UsageAggregateSnapshot, _ rhs: UsageAggregateSnapshot) -> Bool {
            lhs.timeRange == rhs.timeRange
                && lhs.totalRequests == rhs.totalRequests
                && lhs.pricedRequests == rhs.pricedRequests
                && lhs.unpricedRequests == rhs.unpricedRequests
                && lhs.totalInputTokens == rhs.totalInputTokens
                && lhs.totalOutputTokens == rhs.totalOutputTokens
                && lhs.totalThinkingTokens == rhs.totalThinkingTokens
                && lhs.totalCacheReadTokens == rhs.totalCacheReadTokens
                && lhs.totalCacheWrite5mTokens == rhs.totalCacheWrite5mTokens
                && lhs.totalCacheWrite1hTokens == rhs.totalCacheWrite1hTokens
                && lhs.overallCacheHitRate == rhs.overallCacheHitRate
                && lhs.weightedDecodeTokensPerSecond == rhs.weightedDecodeTokensPerSecond
                && lhs.weightedE2ETokensPerSecond == rhs.weightedE2ETokensPerSecond
                && lhs.medianTTFTMs == rhs.medianTTFTMs
                && lhs.totalCostUSD == rhs.totalCostUSD
                && lhs.models == rhs.models
                && lhs.dailyBuckets == rhs.dailyBuckets
                && lhs.requests == rhs.requests
        }

        // Construct turns spanning exact 24H, 7D, 30D, and >30D boundaries so advancing `now`
        // drifts multiple windows simultaneously.
        var turns: [RawUsageTurn] = []
        // 5 turns well inside 24H (-1h..-5h)
        for i in 0..<5 {
            turns.append(
                RawUsageTurn(
                    conversationID: "recent-24h",
                    stepIndex: i + 1,
                    timestamp: t0.addingTimeInterval(-Double((i + 1) * 3_600)),
                    rawModelID: i % 2 == 0 ? "gemini-4-neon" : "claude-opus-4-6",
                    inputTokens: 1_500 + Int64(i * 100),
                    outputTokens: 300 + Int64(i * 40),
                    cacheReadTokens: 12_000,
                    ttftMs: 500 + Int64(i * 50),
                    streamingMs: 2_500 + Int64(i * 200),
                    hasNativeTiming: true,
                    hasExplicitCacheFields: true
                )
            )
        }
        // 2 turns right inside 24H at t0 (-24h + 30s, -24h + 60s) -> age out of 24H at t0 + 120s
        for i in 0..<2 {
            turns.append(
                RawUsageTurn(
                    conversationID: "edge-24h",
                    stepIndex: i + 1,
                    timestamp: t0.addingTimeInterval(-86_400 + Double((i + 1) * 30)),
                    rawModelID: "gemini-4-argon",
                    inputTokens: 2_000,
                    outputTokens: 400,
                    cacheReadTokens: 8_000,
                    ttftMs: 700,
                    streamingMs: 3_000,
                    hasNativeTiming: true,
                    hasExplicitCacheFields: true
                )
            )
        }
        // 1 turn right inside 7D at t0 (-7d + 45s) -> ages out of 7D at t0 + 120s
        turns.append(
            RawUsageTurn(
                conversationID: "edge-7d",
                stepIndex: 1,
                timestamp: t0.addingTimeInterval(-7 * 86_400 + 45),
                rawModelID: "claude-sonnet-4-6",
                inputTokens: 3_000,
                outputTokens: 500,
                cacheReadTokens: 15_000,
                ttftMs: 900,
                streamingMs: 4_000,
                hasNativeTiming: true,
                hasExplicitCacheFields: true
            )
        )
        // 1 turn right inside 30D at t0 (-30d + 45s) -> ages out of 30D at t0 + 120s
        turns.append(
            RawUsageTurn(
                conversationID: "edge-30d",
                stepIndex: 1,
                timestamp: t0.addingTimeInterval(-30 * 86_400 + 45),
                rawModelID: "gemini-4-hydrogen",
                inputTokens: 4_000,
                outputTokens: 600,
                cacheReadTokens: 20_000,
                ttftMs: 650,
                streamingMs: 3_500,
                hasNativeTiming: true,
                hasExplicitCacheFields: true
            )
        )
        // 3 turns in All only (-45d)
        for i in 0..<3 {
            turns.append(
                RawUsageTurn(
                    conversationID: "old-all",
                    stepIndex: i + 1,
                    timestamp: t0.addingTimeInterval(-Double((45 + i) * 86_400)),
                    rawModelID: "gemini-4-neon",
                    inputTokens: 1_000,
                    outputTokens: 200,
                    cacheReadTokens: 5_000,
                    ttftMs: 400,
                    streamingMs: 2_000,
                    hasNativeTiming: true,
                    hasExplicitCacheFields: true
                )
            )
        }

        let index = UsageAggregator.prepareIndex(turns: turns, catalog: catalog, calendar: cal)
        let bundleT0 = index.aggregateAllRanges(now: t0)
        #expect(bundleT0.windowCounts == UsageTimeRangeWindowCounts(day24h: 7, days7: 8, days30: 9, all: 12))

        // Advance clock by 120s: 24H drops 7->5, 7D drops 8->7, 30D drops 9->8, All stays 12.
        let t1 = t0.addingTimeInterval(120)
        let liveT1 = index.windowCounts(now: t1)
        #expect(liveT1 == UsageTimeRangeWindowCounts(day24h: 5, days7: 7, days30: 8, all: 12))

        // 1. Targeted 24H reslice (`upTo: .day24h`) scans ONLY 5 records (NOT 7, 8, or 12!)
        let work24hOnly = UsagePreparedIndex.resliceWorkCount(from: bundleT0.windowCounts, to: liveT1, upTo: .day24h)
        #expect(work24hOnly == 5)
        let bundleAfter24h = index.resliceChangedRanges(from: bundleT0, now: t1, upTo: .day24h)
        let direct24hT1 = UsageAggregator.aggregate(turns: turns, catalog: catalog, timeRange: .day24h, now: t1, calendar: cal)
        #expect(bundleAfter24h.day24h == direct24hT1)
        // Larger ranges remain untouched and preserve their prior windowCounts so future clicks still detect drift!
        #expect(bundleAfter24h.days7 == bundleT0.days7)
        #expect(bundleAfter24h.days30 == bundleT0.days30)
        #expect(bundleAfter24h.all == bundleT0.all)

        // 2. Subsequent click on 7D (`upTo: .days7`) detects 7D drift (8->7) and skips 24H (already 5==5) & 30D/All!
        let work7d = UsagePreparedIndex.resliceWorkCount(from: bundleAfter24h.windowCounts, to: liveT1, upTo: .days7)
        #expect(work7d == 7)
        let bundleAfter7d = index.resliceChangedRanges(from: bundleAfter24h, now: t1, upTo: .days7)
        let direct7dT1 = UsageAggregator.aggregate(turns: turns, catalog: catalog, timeRange: .days7, now: t1, calendar: cal)
        #expect(bundleAfter7d.days7 == direct7dT1)
        #expect(bundleAfter7d.day24h == bundleAfter24h.day24h)
        #expect(bundleAfter7d.days30 == bundleT0.days30)

        // 3. Subsequent click on 30D (`upTo: .days30`) detects 30D drift (9->8) and preserves All (12==12)
        let work30d = UsagePreparedIndex.resliceWorkCount(from: bundleAfter7d.windowCounts, to: liveT1, upTo: .days30)
        #expect(work30d == 8)
        let bundleAfter30d = index.resliceChangedRanges(from: bundleAfter7d, now: t1, upTo: .days30)
        let direct30dT1 = UsageAggregator.aggregate(turns: turns, catalog: catalog, timeRange: .days30, now: t1, calendar: cal)
        #expect(bundleAfter30d.days30 == direct30dT1)
        #expect(bundleAfter30d.all == bundleT0.all)
        // Now zero work remains across all 4 ranges at t1!
        #expect(UsagePreparedIndex.resliceWorkCount(from: bundleAfter30d.windowCounts, to: liveT1, upTo: .all) == 0)

        // 4. Advance clock by 25h so 24H drains completely to 0 (empty 24H edge case)
        let tEmpty24h = t0.addingTimeInterval(25 * 3_600)
        let bundleEmpty24h = index.resliceChangedRanges(from: bundleAfter30d, now: tEmpty24h, upTo: .day24h)
        #expect(bundleEmpty24h.day24h.isEmpty)
        #expect(bundleEmpty24h.day24h.totalRequests == 0)
        #expect(bundleEmpty24h.days7 == bundleAfter30d.days7)

        // 5. Backward clock jump (NTP adjustment back to t0): resliceChangedRanges recovers all 7 turns in 24H!
        let bundleBack = index.resliceChangedRanges(from: bundleEmpty24h, now: t0, upTo: .all)
        for range in UsageTimeRange.allCases {
            let direct = UsageAggregator.aggregate(turns: turns, catalog: catalog, timeRange: range, now: t0, calendar: cal)
            #expect(snapshotMetricsEqual(bundleBack[range], direct), "Backward-clock reslice mismatch for \(range)")
        }

        // 6. Verify O(1) preparedPricing lookup on UsagePreparedIndex matches catalog.resolvePricing
        for summary in bundleT0.all.models {
            let fast = index.resolvePricing(forFamilyID: summary.canonicalFamilyID, at: summary.latestPricedTimestamp)
            let direct = catalog.resolvePricing(for: summary.canonicalFamilyID, displayLabel: summary.displayName, at: summary.latestPricedTimestamp)
            #expect(fast == direct)
        }
    }

    @Test("Performance gate: single-model dominance (20,000 turns on 1 model) stays O(N) zero-CoW and 24H-only drift reslice avoids full-index scan")
    func testSingleModelDominanceZeroCoWAndFast24HPartialReslice() {
        let now = Date(timeIntervalSince1970: 1_796_200_000)
        let cal = utcCalendar()
        let catalog = BundledPricingSnapshot.defaultCatalog

        var turns: [RawUsageTurn] = []
        turns.reserveCapacity(20_000)
        // 300 turns inside 24H (spread so advancing clock by 5 minutes ages out a few 24H turns)
        for i in 0..<300 {
            turns.append(
                RawUsageTurn(
                    conversationID: "single-24h-\(i / 20)",
                    stepIndex: (i % 20) + 1,
                    timestamp: now.addingTimeInterval(-Double(i * 288)),
                    rawModelID: "gemini-4-neon-xhigh",
                    displayLabel: "Gemini 4 Neon (XHigh)",
                    inputTokens: 4_000,
                    outputTokens: 600,
                    cacheReadTokens: 40_000,
                    ttftMs: Int64(500 + (i % 1_000)),
                    streamingMs: Int64(3_000 + (i % 5_000)),
                    hasNativeTiming: true,
                    hasExplicitCacheFields: true
                )
            )
        }
        // 19,700 older turns on the SAME single model family (2d..45d ago)
        for i in 0..<19_700 {
            turns.append(
                RawUsageTurn(
                    conversationID: "single-hist-\(i / 40)",
                    stepIndex: (i % 40) + 1,
                    timestamp: now.addingTimeInterval(-Double(2 * 86_400 + i * 180)),
                    rawModelID: "gemini-4-neon-xhigh",
                    displayLabel: "Gemini 4 Neon (XHigh)",
                    inputTokens: 4_000,
                    outputTokens: 600,
                    cacheReadTokens: 40_000,
                    ttftMs: Int64(500 + (i % 1_000)),
                    streamingMs: Int64(3_000 + (i % 5_000)),
                    hasNativeTiming: true,
                    hasExplicitCacheFields: true
                )
            )
        }

        let clock = ContinuousClock()
        var index = UsageAggregator.prepareIndex(turns: [], catalog: catalog, calendar: cal)
        var bundle = UsageTimeRangeSnapshotBundle(
            referenceDate: now,
            day24h: .empty(timeRange: .day24h),
            days7: .empty(timeRange: .days7),
            days30: .empty(timeRange: .days30),
            all: .empty(timeRange: .all)
        )

        let buildElapsed = clock.measure {
            index = UsageAggregator.prepareIndex(
                turns: turns,
                catalog: catalog,
                calendar: cal,
                assumeDeduplicated: true
            )
            bundle = index.aggregateAllRanges(now: now)
        }
        #expect(bundle.all.totalRequests == 20_000)
        #expect(bundle.all.models.count == 1)
        #expect(bundle.day24h.totalRequests == 300)
        #expect(buildElapsed < .seconds(2), "Single-model 20k build+bundle took \(buildElapsed), expected < 2s in Debug")

        // Perform 20 consecutive 24H-only drift reslices (`upTo: .day24h`) across a 20k-turn index:
        // must scan only ~300 records per drift and finish well under 80ms total in Debug!
        var latestBundle = bundle
        let driftResliceElapsed = clock.measure {
            for step in 1...20 {
                let steppedNow = now.addingTimeInterval(Double(step * 300))
                latestBundle = index.resliceChangedRanges(from: latestBundle, now: steppedNow, upTo: .day24h)
            }
        }
        #expect(latestBundle.day24h.totalRequests < 300)
        #expect(latestBundle.all.totalRequests == 20_000)
        #expect(driftResliceElapsed < .milliseconds(80), "20x 24H-only partial reslices over 20k index took \(driftResliceElapsed), expected < 80ms in Debug")
    }

    @Test("CC Switch parity: estimated speed thresholds & weighted aggregate, displayModelID tiers, UsageRangePreset cutoffs, and HourlyUsageBucket conservation")
    func testCCSwitchEstimatedSpeedPresetsHourlyAndDisplayModelID() throws {
        let catalog = BundledPricingSnapshot.defaultCatalog
        let cal = utcCalendar()
        // 2026-12-02 18:30:00 UTC
        let now = Date(timeIntervalSince1970: 1_796_236_200)

        let turns: [RawUsageTurn] = [
            // Turn 1 (today 18:00): output=1811, ttft=8500ms, streaming=21900ms => total=30400ms => estSpeed = 1811 / 30.4 = 59.572...
            RawUsageTurn(
                conversationID: "cc-1",
                stepIndex: 1,
                timestamp: now.addingTimeInterval(-1_800),
                rawModelID: "gemini-4-carbon",
                displayLabel: "Gemini 4 Carbon (Medium)",
                inputTokens: 2_805,
                outputTokens: 1_811,
                thinkingTokens: 1_100,
                cacheReadTokens: 153_000,
                ttftMs: 8_500,
                streamingMs: 21_900,
                hasNativeTiming: true,
                hasExplicitCacheFields: true
            ),
            // Turn 2 (today 15:00): output=150 (<200 threshold => estimated speed excluded!)
            RawUsageTurn(
                conversationID: "cc-1",
                stepIndex: 2,
                timestamp: now.addingTimeInterval(-3 * 3_600),
                rawModelID: "gemini-flash-worker-agy",
                displayLabel: "gemini-4-hydrogen-tiered-high",
                inputTokens: 1_000,
                outputTokens: 150,
                cacheReadTokens: 20_000,
                ttftMs: 800,
                streamingMs: 1_200,
                hasNativeTiming: true,
                hasExplicitCacheFields: true
            ),
            // Turn 3 (yesterday 22:00 UTC, within rolling 24H but BEFORE today 00:00 UTC!)
            RawUsageTurn(
                conversationID: "cc-2",
                stepIndex: 1,
                timestamp: now.addingTimeInterval(-20.5 * 3_600),
                rawModelID: "gemini-pro-orchestrator",
                displayLabel: "Orchestrator (Carbon)",
                inputTokens: 3_000,
                outputTokens: 1_200,
                cacheReadTokens: 40_000,
                ttftMs: 2_000,
                streamingMs: 10_000,
                hasNativeTiming: true,
                hasExplicitCacheFields: true
            ),
            // Turn 4 (10 days ago: inside 14D and 30D, outside 7D)
            RawUsageTurn(
                conversationID: "cc-3",
                stepIndex: 1,
                timestamp: now.addingTimeInterval(-10 * 86_400),
                rawModelID: "gemini-4-argon",
                displayLabel: "Gemini 4 Argon (High)",
                inputTokens: 4_000,
                outputTokens: 800,
                cacheReadTokens: 60_000,
                ttftMs: 1_500,
                streamingMs: 8_500,
                hasNativeTiming: true,
                hasExplicitCacheFields: true
            )
        ]

        let index = UsageAggregator.prepareIndex(turns: turns, catalog: catalog, calendar: cal)

        let todaySnap = index.aggregate(preset: .today, now: now, calendar: cal)
        let last24hSnap = index.aggregate(preset: .last24h, now: now, calendar: cal)
        let days14Snap = index.aggregate(preset: .days14, now: now, calendar: cal)

        // Today excludes Turn 3 (yesterday 22:00 UTC), while Last24H includes Turn 3!
        #expect(todaySnap.totalRequests == 2)
        #expect(last24hSnap.totalRequests == 3)
        #expect(days14Snap.totalRequests == 4)

        // Hourly buckets conservation on `.today` and `.last24h`
        #expect(todaySnap.hourlyBuckets.reduce(0) { $0 + $1.requestCount } == todaySnap.totalRequests)
        #expect(todaySnap.hourlyBuckets.reduce(Int64(0)) { $0 + $1.totalTokens } == todaySnap.totalTokens)
        #expect(last24hSnap.hourlyBuckets.reduce(0) { $0 + $1.requestCount } == last24hSnap.totalRequests)

        // Turn 1 estimated speed = 1811 / 30.4 ≈ 59.572 tok/s; Turn 2 excluded (< 200 output)
        let t1 = try #require(todaySnap.requests.first { $0.turnKey == TurnKey(conversationID: "cc-1", stepIndex: 1) })
        let t2 = try #require(todaySnap.requests.first { $0.turnKey == TurnKey(conversationID: "cc-1", stepIndex: 2) })
        let t3 = try #require(last24hSnap.requests.first { $0.turnKey == TurnKey(conversationID: "cc-2", stepIndex: 1) })

        let t1Est = try #require(t1.estimatedTokensPerSecond)
        #expect(abs(t1Est - (1_811.0 / 30.4)) < 1e-6)
        #expect(t1.effectiveDisplayModelID == "gemini-4-carbon-medium")

        #expect(t2.estimatedTokensPerSecond == nil)
        #expect(t2.estimatedSpeedExclusionReason == .tooFewOutputTokens)
        #expect(t2.effectiveDisplayModelID == "gemini-4-hydrogen-tiered-high")

        // Orchestrator alias resolves to concrete family instead of "orchestrator-carbon"
        #expect(t3.effectiveDisplayModelID == "gemini-4-carbon")
        let t3Est = try #require(t3.estimatedTokensPerSecond)
        #expect(abs(t3Est - 100.0) < 1e-6) // 1200 / 12.0s

        // Weighted estimated speed across Last24H = (1811 + 1200) / ((30400 + 12000) / 1000) = 3011 / 42.4
        let weighted24h = try #require(last24hSnap.weightedEstimatedTokensPerSecond)
        #expect(abs(weighted24h - (3_011.0 / 42.4)) < 1e-6)
    }
}

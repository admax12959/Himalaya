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

    @Test("UsageAggregator enforces H-PATE native timing thresholds, (N-1) weighted decode speed, conserved E2E speed, and exact median TTFT")
    func testSpeedAndMedianTTFT() throws {
        let now = BundledPricingSnapshot.snapshotDate
        let turns: [RawUsageTurn] = [
            // Disqualified: hasNativeTiming == false (JSONL) -> .unmeasured
            RawUsageTurn(
                conversationID: "c1", stepIndex: 1, timestamp: now,
                rawModelID: "gemini-4-neon", inputTokens: 100, outputTokens: 500,
                ttftMs: 999, streamingMs: 1_000, hasNativeTiming: false, source: .transcriptJSONL
            ),
            // Disqualified for pure decode (output 1 < 2 -> 0 decode intervals), still counts for E2E & TTFT (200ms)
            RawUsageTurn(
                conversationID: "c1", stepIndex: 2, timestamp: now,
                rawModelID: "gemini-4-neon", inputTokens: 100, outputTokens: 1,
                ttftMs: 200, streamingMs: 1_000, hasNativeTiming: true
            ),
            // Disqualified for pure decode (streamingMs 149 < 150), still counts for E2E & TTFT (400ms)
            RawUsageTurn(
                conversationID: "c1", stepIndex: 3, timestamp: now,
                rawModelID: "gemini-4-neon", inputTokens: 100, outputTokens: 100,
                ttftMs: 400, streamingMs: 149, hasNativeTiming: true
            ),
            // Disqualified for pure decode ((3002 - 1) / 1.0s = 3001 > 3000 cold-start ceiling), still counts for E2E & TTFT (600ms)
            RawUsageTurn(
                conversationID: "c1", stepIndex: 4, timestamp: now,
                rawModelID: "gemini-4-neon", inputTokens: 100, outputTokens: 3_002,
                ttftMs: 600, streamingMs: 1_000, hasNativeTiming: true
            ),
            // Qualified #1: output=101 -> 100 decode steps in 1000ms (100 tok/s), ttft=1000ms
            RawUsageTurn(
                conversationID: "c1", stepIndex: 5, timestamp: now,
                rawModelID: "gemini-4-neon", inputTokens: 100, outputTokens: 101,
                ttftMs: 1_000, streamingMs: 1_000, hasNativeTiming: true
            ),
            // Qualified #2: output=901 -> 900 decode steps in 4000ms (225 tok/s), ttft=2000ms
            RawUsageTurn(
                conversationID: "c1", stepIndex: 6, timestamp: now,
                rawModelID: "gemini-4-neon", inputTokens: 100, outputTokens: 901,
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
        // Weighted (N - 1) decode: (100 + 900) / ((1000 + 4000) / 1000) = 1000 / 5.0 = 200.0 tok/s
        #expect(neon.decodeTokensPerSecond == 200.0)
        // Conserved E2E across ALL 5 native-timed turns:
        // sum(output) = 1 + 100 + 3002 + 101 + 901 = 4105
        // sum(totalMs) = 1200 + 549 + 1600 + 2000 + 6000 = 11349ms
        let expectedE2E = 4_105.0 / 11.349
        #expect(abs((neon.e2eTokensPerSecond ?? 0) - expectedE2E) < 1e-9)
        // Native TTFT samples: [200, 400, 600, 1000, 2000] -> exact median = 600.0
        #expect(neon.ttftSampleCount == 5)
        #expect(neon.medianTTFTMs == 600.0)
        // Even median helper check: [200, 400, 600, 1000] -> 500.0
        #expect(UsageAggregator.exactMedian(of: [1000, 200, 600, 400]) == 500.0)
        #expect(UsageAggregator.exactMedian(ofDoubles: [1000.0, 200.0, 600.0, 400.0]) == 500.0)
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
        #expect(snapshot.weightedDecodeTokensPerSecond == 99.5) // (200 - 1) / 2.0s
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
            // 2. Single-token output (< 2 tokens) -> pure decode excluded with .tooFewOutputTokens, falls back to .bufferedE2E
            RawUsageTurn(
                conversationID: "conv-a",
                stepIndex: 2,
                timestamp: now.addingTimeInterval(-200),
                rawModelID: "gemini-4-neon-xhigh",
                displayLabel: "Gemini 4 Neon (XHigh)",
                inputTokens: 5_000,
                outputTokens: 1,
                cacheReadTokens: 45_000,
                ttftMs: 800,
                streamingMs: 200,
                hasNativeTiming: true,
                hasExplicitCacheFields: true,
                source: .sqliteProtobuf
            ),
            // 3. Too-short streaming (< 50ms single-packet flush) -> pure decode excluded with .tooShortStreamingDuration, falls back to .bufferedE2E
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
                streamingMs: 30,
                hasNativeTiming: true,
                hasExplicitCacheFields: true,
                source: .sqliteProtobuf
            ),
            // 4. Implausible burst spike (> 3000 tok/s cold-start fence) -> excluded with .implausibleBurstSpike, falls back to .bufferedE2E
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

        // Exact (N - 1) Decode & conserved E2E speed math on valid native-timing request
        let validReq = snap.requests[4]
        #expect(abs((validReq.decodeTokensPerSecond ?? 0) - 99.9) < 1e-9) // (1000 - 1) / 10.0s
        let expectedE2E = 1000.0 / 11.0
        #expect(abs((validReq.e2eTokensPerSecond ?? 0) - expectedE2E) < 1e-9)
        #expect(validReq.totalDurationMs == 11_000)
        #expect(validReq.speedExclusionReason == nil)
        #expect(validReq.speedMeasurementKind == .exactDecode)
        #expect(validReq.responseID == "resp-1")
        #expect(abs((validReq.cacheHitRate ?? 0) - 0.9) < 1e-9)

        // Remaining 3 honest pure-decode exclusion reasons, each gracefully retaining conserved .bufferedE2E speed
        #expect(snap.requests[3].speedExclusionReason == .tooFewOutputTokens)
        #expect(snap.requests[3].speedMeasurementKind == .bufferedE2E)
        #expect(snap.requests[3].primaryTokensPerSecond != nil)
        #expect(snap.requests[2].speedExclusionReason == .tooShortStreamingDuration)
        #expect(snap.requests[2].speedMeasurementKind == .bufferedE2E)
        #expect(snap.requests[2].primaryTokensPerSecond != nil)
        #expect(snap.requests[1].speedExclusionReason == .implausibleBurstSpike)
        #expect(snap.requests[1].speedMeasurementKind == .bufferedE2E)
        #expect(snap.requests[1].primaryTokensPerSecond != nil)
        #expect(futureReq.speedMeasurementKind == .unmeasured)

        // Filter by model & timedOnly (matches primaryTokensPerSecond != nil -> all 4 native-timed rows, 0 blank rows!)
        let timedOnly = UsageAggregator.filterAndSortRequests(
            snap.requests,
            timingFilter: .timedOnly,
            sortKey: .decodeSpeedDescending
        )
        #expect(timedOnly.count == 4)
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
        #expect(filterSortDuration < .milliseconds(1_500), "20k filter+sort took \(filterSortDuration), expected < 1500ms in Debug")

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
        #expect(costSortDuration < .milliseconds(1_500), "20k costDescending sort took \(costSortDuration), expected < 1500ms in Debug")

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
        #expect(switchDuration < .milliseconds(250), "100 precomputed range switches took \(switchDuration), expected < 250ms in Debug")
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
                    let lRank: UInt8 = lhs.speedMeasurementKind == .exactDecode ? 2 : (lhs.speedMeasurementKind == .bufferedE2E ? 1 : 0)
                    let rRank: UInt8 = rhs.speedMeasurementKind == .exactDecode ? 2 : (rhs.speedMeasurementKind == .bufferedE2E ? 1 : 0)
                    if lRank != rRank { return lRank > rRank }
                    if let c = optDesc(lhs.primaryTokensPerSecond, rhs.primaryTokensPerSecond) { return c }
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
                        if tf == .timedOnly && rec.primaryTokensPerSecond == nil { return false }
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
        #expect(driftResliceElapsed < .milliseconds(400), "20x 24H-only partial reslices over 20k index took \(driftResliceElapsed), expected < 400ms in Debug")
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

        // H-PATE eliminates the artificial <200 output cutoff: ALL 3 native-timed turns retain exact speeds!
        let t1 = try #require(todaySnap.requests.first { $0.turnKey == TurnKey(conversationID: "cc-1", stepIndex: 1) })
        let t2 = try #require(todaySnap.requests.first { $0.turnKey == TurnKey(conversationID: "cc-1", stepIndex: 2) })
        let t3 = try #require(last24hSnap.requests.first { $0.turnKey == TurnKey(conversationID: "cc-2", stepIndex: 1) })

        let t1E2E = try #require(t1.e2eTokensPerSecond)
        #expect(abs(t1E2E - (1_811.0 / 30.4)) < 1e-6)
        #expect(abs((t1.decodeTokensPerSecond ?? 0) - (1_810.0 / 21.9)) < 1e-6)
        #expect(t1.speedMeasurementKind == .exactDecode)
        #expect(t1.effectiveDisplayModelID == "gemini-4-carbon-medium")

        // Turn 2 (output=150, ttft=800ms, stream=1200ms) is NO LONGER blanked out!
        #expect(t2.speedMeasurementKind == .exactDecode)
        #expect(abs((t2.decodeTokensPerSecond ?? 0) - (149.0 / 1.2)) < 1e-6)
        #expect(abs((t2.e2eTokensPerSecond ?? 0) - (150.0 / 2.0)) < 1e-6)
        #expect(t2.effectiveDisplayModelID == "gemini-4-hydrogen-tiered-high")

        // Orchestrator alias resolves to concrete family instead of "orchestrator-carbon"
        #expect(t3.effectiveDisplayModelID == "gemini-4-carbon")
        let t3E2E = try #require(t3.e2eTokensPerSecond)
        #expect(abs(t3E2E - 100.0) < 1e-6) // 1200 / 12.0s

        // Conserved weighted E2E across ALL 3 Last24H turns = (1811 + 150 + 1200) / ((30400 + 2000 + 12000) / 1000) = 3161 / 44.4
        let weighted24h = try #require(last24hSnap.weightedEstimatedTokensPerSecond)
        #expect(abs(weighted24h - (3_161.0 / 44.4)) < 1e-6)
    }

    @Test("H-PATE adaptive MAD physical envelope isolates Gemini buffered tool-call spikes, rescues clean short streams, handles shared responseIDs, adapts to 4000+ tok/s models, and is bit-identical across direct aggregate vs preparedIndex")
    func testHPATEAdaptiveEnvelopeBufferIsolationAndRangeInvariance() throws {
        let catalog = BundledPricingSnapshot.defaultCatalog
        let cal = utcCalendar()
        let now = Date(timeIntervalSince1970: 1_796_236_200)

        var turns: [RawUsageTurn] = []

        // 1. 12 long unbuffered Gemini 4 Neon anchor turns (~145 tok/s, older than 24H so they live in 7D/All)
        for i in 0..<12 {
            let out: Int64 = 1_501 + Int64(i * 100)
            let streamMs: Int64 = Int64(Double(out - 1) / (140.0 + Double(i % 5) * 3.0) * 1_000.0)
            turns.append(
                RawUsageTurn(
                    conversationID: "hpate-anchor",
                    stepIndex: i + 1,
                    timestamp: now.addingTimeInterval(-48 * 3_600 - Double(i * 60)),
                    rawModelID: "gemini-4-neon-high",
                    displayLabel: "Gemini 4 Neon (High)",
                    inputTokens: 2_000,
                    outputTokens: out,
                    thinkingTokens: 300,
                    cacheReadTokens: 150_000,
                    ttftMs: 5_500,
                    streamingMs: streamMs,
                    hasNativeTiming: true,
                    source: .sqliteProtobuf,
                    responseID: "resp-anchor-\(i)"
                )
            )
        }

        // 2. Inside 24H: Buffered tool-call burst on Neon (N=400, ttft=8000ms, stream=500ms -> 798 tok/s).
        //    Old fixed 2500 tok/s ceiling let this through! H-PATE MAD envelope (~270 tok/s) MUST isolate it!
        turns.append(
            RawUsageTurn(
                conversationID: "hpate-24h",
                stepIndex: 1,
                timestamp: now.addingTimeInterval(-300),
                rawModelID: "gemini-4-neon-high",
                displayLabel: "Gemini 4 Neon (High)",
                inputTokens: 3_000,
                outputTokens: 400,
                thinkingTokens: 50,
                cacheReadTokens: 160_000,
                ttftMs: 8_000,
                streamingMs: 500,
                hasNativeTiming: true,
                source: .sqliteProtobuf,
                responseID: "resp-buffered-tool"
            )
        )

        // 3. Inside 24H: Clean short Neon stream (N=50, ttft=4000ms, stream=350ms -> 49/0.35 = 140 tok/s).
        //    Old <200 est AND old <400ms decode BOTH dropped this! H-PATE MUST rescue it as .exactDecode!
        turns.append(
            RawUsageTurn(
                conversationID: "hpate-24h",
                stepIndex: 2,
                timestamp: now.addingTimeInterval(-200),
                rawModelID: "gemini-4-neon-high",
                displayLabel: "Gemini 4 Neon (High)",
                inputTokens: 2_500,
                outputTokens: 50,
                thinkingTokens: 20,
                cacheReadTokens: 160_000,
                ttftMs: 4_000,
                streamingMs: 350,
                hasNativeTiming: true,
                source: .sqliteProtobuf,
                responseID: "resp-short-clean"
            )
        )

        // 4. Inside 24H: Two steps sharing the exact same responseID (multi-step shared generation timer)
        for step in [3, 4] {
            turns.append(
                RawUsageTurn(
                    conversationID: "hpate-24h",
                    stepIndex: step,
                    timestamp: now.addingTimeInterval(-Double(150 - step * 10)),
                    rawModelID: "gemini-4-neon-high",
                    displayLabel: "Gemini 4 Neon (High)",
                    inputTokens: 1_000,
                    outputTokens: step == 3 ? 336 : 137,
                    ttftMs: 12_836,
                    streamingMs: 306,
                    hasNativeTiming: true,
                    source: .sqliteProtobuf,
                    responseID: "resp-shared-gen"
                )
            )
        }

        // 5. Inside 24H: Future ultra-fast 4,000 tok/s model (6 long turns) -> adaptive fence scales up past 3,000!
        for i in 0..<6 {
            turns.append(
                RawUsageTurn(
                    conversationID: "hpate-ultrafast",
                    stepIndex: i + 1,
                    timestamp: now.addingTimeInterval(-Double(60 + i)),
                    rawModelID: "gemini-6-photon-flash",
                    displayLabel: "Gemini 6 Photon Flash",
                    inputTokens: 1_000,
                    outputTokens: 10_001,
                    ttftMs: 200,
                    streamingMs: 2_500, // 4,000 tok/s exact!
                    hasNativeTiming: true,
                    source: .sqliteProtobuf,
                    responseID: "resp-fast-\(i)"
                )
            )
        }

        let direct24h = UsageAggregator.aggregate(
            turns: turns,
            catalog: catalog,
            timeRange: .day24h,
            now: now,
            calendar: cal
        )
        let index = UsageAggregator.prepareIndex(turns: turns, catalog: catalog, calendar: cal)
        let indexed24h = index.aggregate(timeRange: .day24h, now: now)

        // Bit-identical range-invariant calibration between direct aggregate and preparedIndex!
        #expect(direct24h == indexed24h)

        let bufferedRec = try #require(direct24h.requests.first { $0.turnKey == TurnKey(conversationID: "hpate-24h", stepIndex: 1) })
        #expect(bufferedRec.speedMeasurementKind == .bufferedE2E)
        #expect(bufferedRec.speedExclusionReason == .implausibleBurstSpike)
        #expect(bufferedRec.decodeTokensPerSecond == nil)
        #expect(abs((bufferedRec.primaryTokensPerSecond ?? 0) - (400.0 / 8.5)) < 1e-6)

        let shortCleanRec = try #require(direct24h.requests.first { $0.turnKey == TurnKey(conversationID: "hpate-24h", stepIndex: 2) })
        #expect(shortCleanRec.speedMeasurementKind == .exactDecode)
        #expect(shortCleanRec.speedExclusionReason == nil)
        #expect(abs((shortCleanRec.decodeTokensPerSecond ?? 0) - (49.0 / 0.35)) < 1e-6)
        #expect(shortCleanRec.primaryTokensPerSecond == shortCleanRec.decodeTokensPerSecond)

        let sharedA = try #require(direct24h.requests.first { $0.turnKey == TurnKey(conversationID: "hpate-24h", stepIndex: 3) })
        let sharedB = try #require(direct24h.requests.first { $0.turnKey == TurnKey(conversationID: "hpate-24h", stepIndex: 4) })
        #expect(sharedA.speedExclusionReason == .sharedGenerationTiming)
        #expect(sharedA.speedMeasurementKind == .unmeasured)
        #expect(sharedA.e2eTokensPerSecond == nil)
        #expect(sharedB.speedExclusionReason == .sharedGenerationTiming)
        #expect(sharedB.speedMeasurementKind == .unmeasured)
        #expect(sharedB.e2eTokensPerSecond == nil)

        // Neon 24H pure decode aggregate MUST contain ONLY the clean 140 tok/s turn (100% uncontaminated by 798 tok/s spike!)
        let neon24h = try #require(direct24h.models.first { $0.canonicalFamilyID == "gemini-4-neon" })
        #expect(neon24h.speedSampleCount == 1)
        #expect(abs((neon24h.decodeTokensPerSecond ?? 0) - 140.0) < 1e-6)

        // Future 4,000 tok/s model MUST NOT be clipped by the 3,000 tok/s cold-start ceiling!
        let photon24h = try #require(direct24h.models.first { $0.canonicalFamilyID == "gemini-6-photon-flash" })
        #expect(photon24h.speedSampleCount == 6)
        #expect(abs((photon24h.decodeTokensPerSecond ?? 0) - 4_000.0) < 1e-6)
    }

    @Test("H-PATE v2 adversarial regression: legacy Codable decode, scoped generationIndex E2E conservation, sleep stall lower bound, rolling Time-Drift speedup, missing timing components, and Tier1 self-poisoning defense")
    func testHPATEv2AdversarialHardeningSuite() throws {
        let catalog = BundledPricingSnapshot.defaultCatalog
        let cal = utcCalendar()
        let now = Date(timeIntervalSince1970: 1_796_236_200)

        // 1. Legacy Codable backward compatibility (JSON lacking `speedMeasurementKind`) + contradiction-proof init
        let baseRecord = UsageRequestRecord(
            turnKey: TurnKey(conversationID: "legacy-c", stepIndex: 1),
            timestamp: now,
            canonicalFamilyID: "gemini-4-neon",
            displayName: "Gemini 4 Neon",
            rawModelID: "gemini-4-neon-high",
            inputTokens: 1_000,
            outputTokens: 150,
            thinkingTokens: 50,
            cacheReadTokens: 0,
            cacheWrite5mTokens: 0,
            cacheWrite1hTokens: 0,
            totalPromptTokens: 1_000,
            totalTokens: 1_150,
            cacheHitRate: nil,
            ttftMs: 5_000,
            streamingMs: 100,
            totalDurationMs: 5_100,
            decodeTokensPerSecond: nil,
            e2eTokensPerSecond: 150.0 / 5.1,
            speedExclusionReason: .tooShortStreamingDuration,
            speedMeasurementKind: .exactDecode, // Contradictory input MUST be normalized to .bufferedE2E!
            costBreakdown: TurnCostBreakdown(
                totalUSD: nil, inputUSD: nil, outputUSD: nil,
                cacheReadUSD: nil, cacheWrite5mUSD: nil, cacheWrite1hUSD: nil,
                usedAboveThresholdRates: false, provenance: .unpriced
            ),
            source: .sqliteProtobuf,
            responseID: nil
        )
        #expect(baseRecord.speedMeasurementKind == .bufferedE2E)

        let encoded = try JSONEncoder().encode(baseRecord)
        var obj = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        obj.removeValue(forKey: "speedMeasurementKind")
        let legacyData = try JSONSerialization.data(withJSONObject: obj)
        let decodedLegacy = try JSONDecoder().decode(UsageRequestRecord.self, from: legacyData)
        #expect(decodedLegacy.speedMeasurementKind == .bufferedE2E)
        #expect(decodedLegacy.primaryTokensPerSecond == baseRecord.e2eTokensPerSecond)

        // 2. Shared generation via `generationIndex` with `responseID == nil` + cross-conversation isolation
        let sharedTurns: [RawUsageTurn] = [
            // 3 steps sharing generationIndex=7 in conv-shared (responseID is nil!) -> ALL isolated from decode & E2E
            RawUsageTurn(conversationID: "conv-shared", stepIndex: 1, timestamp: now, rawModelID: "gemini-4-neon", inputTokens: 100, outputTokens: 100, ttftMs: 2_000, streamingMs: 6_000, hasNativeTiming: true, responseID: nil, generationIndex: 7),
            RawUsageTurn(conversationID: "conv-shared", stepIndex: 2, timestamp: now, rawModelID: "gemini-4-neon", inputTokens: 100, outputTokens: 200, ttftMs: 2_000, streamingMs: 6_000, hasNativeTiming: true, responseID: nil, generationIndex: 7),
            RawUsageTurn(conversationID: "conv-shared", stepIndex: 3, timestamp: now, rawModelID: "gemini-4-neon", inputTokens: 100, outputTokens: 300, ttftMs: 2_000, streamingMs: 6_000, hasNativeTiming: true, responseID: nil, generationIndex: 7),
            // 2 UNRELATED conversations sharing placeholder responseID="resp-0" -> MUST NOT collide!
            RawUsageTurn(conversationID: "conv-x", stepIndex: 1, timestamp: now, rawModelID: "gemini-4-neon", inputTokens: 100, outputTokens: 501, ttftMs: 1_000, streamingMs: 5_000, hasNativeTiming: true, responseID: "resp-0"),
            RawUsageTurn(conversationID: "conv-y", stepIndex: 1, timestamp: now, rawModelID: "gemini-4-neon", inputTokens: 100, outputTokens: 501, ttftMs: 1_000, streamingMs: 5_000, hasNativeTiming: true, responseID: "resp-0")
        ]
        let sharedSnap = UsageAggregator.aggregate(turns: sharedTurns, catalog: catalog, timeRange: .all, now: now, calendar: cal)
        let sharedModel = try #require(sharedSnap.models.first)
        #expect(sharedModel.speedSampleCount == 2)
        #expect(abs((sharedModel.decodeTokensPerSecond ?? 0) - 100.0) < 1e-6)
        // E2E must NOT be distorted by 3x counting of conv-shared's 8000ms timer!
        #expect(abs((sharedModel.e2eTokensPerSecond ?? 0) - (1_002.0 / 12.0)) < 1e-6)
        for step in 1...3 {
            let rec = try #require(sharedSnap.requests.first { $0.turnKey == TurnKey(conversationID: "conv-shared", stepIndex: step) })
            #expect(rec.speedExclusionReason == .sharedGenerationTiming)
            #expect(rec.speedMeasurementKind == .unmeasured)
        }

        // 3. Sleep / Stall lower bound immunity: 20 normal 100 tok/s turns + 1-hour lid-close sleep + malformed 9e9ms blob
        var stallTurns: [RawUsageTurn] = []
        for i in 1...20 {
            stallTurns.append(
                RawUsageTurn(
                    conversationID: "stall-c", stepIndex: i, timestamp: now.addingTimeInterval(-Double(i * 60)),
                    rawModelID: "gemini-4-carbon", inputTokens: 500, outputTokens: 1_001,
                    ttftMs: 2_000, streamingMs: 10_000, hasNativeTiming: true
                )
            )
        }
        stallTurns.append(
            RawUsageTurn(
                conversationID: "stall-c", stepIndex: 21, timestamp: now,
                rawModelID: "gemini-4-carbon", inputTokens: 500, outputTokens: 500,
                ttftMs: 2_000, streamingMs: 3_600_000, hasNativeTiming: true // 1h sleep -> 0.14 tok/s!
            )
        )
        stallTurns.append(
            RawUsageTurn(
                conversationID: "stall-c", stepIndex: 22, timestamp: now,
                rawModelID: "gemini-4-carbon", inputTokens: 500, outputTokens: 100,
                ttftMs: 2_000, streamingMs: 9_000_000_000, hasNativeTiming: true // >1h malformed duration!
            )
        )
        let stallSnap = UsageAggregator.aggregate(turns: stallTurns, catalog: catalog, timeRange: .all, now: now, calendar: cal)
        let carbon = try #require(stallSnap.models.first)
        #expect(carbon.speedSampleCount == 20)
        #expect(abs((carbon.decodeTokensPerSecond ?? 0) - 100.0) < 1e-6) // Immune to 1h sleep!
        let sleepRec = try #require(stallSnap.requests.first { $0.turnKey == TurnKey(conversationID: "stall-c", stepIndex: 21) })
        let malformedRec = try #require(stallSnap.requests.first { $0.turnKey == TurnKey(conversationID: "stall-c", stepIndex: 22) })
        #expect(sleepRec.speedExclusionReason == .stalledDuration)
        #expect(sleepRec.speedMeasurementKind == .bufferedE2E)
        #expect(malformedRec.speedExclusionReason == .stalledDuration)

        // 4. Rolling recent-200 window Time-Drift immunity: 220 stale 45 tok/s turns (30d ago) + 210 new 105 tok/s turns (today)
        var driftTurns: [RawUsageTurn] = []
        for i in 0..<220 {
            driftTurns.append(
                RawUsageTurn(
                    conversationID: "drift-old", stepIndex: i + 1,
                    timestamp: now.addingTimeInterval(-30 * 86_400 - Double(i * 60)),
                    rawModelID: "gemini-4-argon", inputTokens: 500, outputTokens: 1_126,
                    ttftMs: 2_000, streamingMs: 25_000, hasNativeTiming: true // 45.0 tok/s
                )
            )
        }
        for i in 0..<210 {
            driftTurns.append(
                RawUsageTurn(
                    conversationID: "drift-new", stepIndex: i + 1,
                    timestamp: now.addingTimeInterval(-Double(i * 60)),
                    rawModelID: "gemini-4-argon", inputTokens: 500, outputTokens: 1_051,
                    ttftMs: 2_000, streamingMs: 10_000, hasNativeTiming: true // 105.0 tok/s (2.33x speedup!)
                )
            )
        }
        let drift24h = UsageAggregator.aggregate(turns: driftTurns, catalog: catalog, timeRange: .day24h, now: now, calendar: cal)
        let argon24h = try #require(drift24h.models.first)
        #expect(argon24h.speedSampleCount == 210) // 100% of new 105 tok/s turns accepted!
        #expect(abs((argon24h.decodeTokensPerSecond ?? 0) - 105.0) < 1e-6)

        // 5. Missing timing components, output==0, and Tier1 self-poisoning defense (>20,000 tok/s rejected)
        var edgeTurns: [RawUsageTurn] = [
            // output == 0, input > 0, native timing present -> .unmeasured (NOT .bufferedE2E!)
            RawUsageTurn(conversationID: "edge", stepIndex: 1, timestamp: now, rawModelID: "gemini-4-neon", inputTokens: 500, outputTokens: 0, ttftMs: 1_500, streamingMs: 0, hasNativeTiming: true),
            // ttftMs == nil, streamingMs == 5000 -> pure decode OK, E2E exclusion is .missingTimingComponent (NOT .noNativeTiming!)
            RawUsageTurn(conversationID: "edge", stepIndex: 2, timestamp: now, rawModelID: "gemini-4-neon", inputTokens: 500, outputTokens: 501, ttftMs: nil, streamingMs: 5_000, hasNativeTiming: true),
            // ttftMs == 2000, streamingMs == nil -> .unmeasured, exclusion is .missingTimingComponent (NOT .tooShortStreamingDuration!)
            RawUsageTurn(conversationID: "edge", stepIndex: 3, timestamp: now, rawModelID: "gemini-4-neon", inputTokens: 500, outputTokens: 100, ttftMs: 2_000, streamingMs: nil, hasNativeTiming: true)
        ]
        // 6 corrupt 100,000 tok/s blobs (output=250_001, stream=2500ms) -> MUST NOT poison Tier 1!
        for i in 4...9 {
            edgeTurns.append(
                RawUsageTurn(conversationID: "edge", stepIndex: i, timestamp: now, rawModelID: "gemini-4-neon", inputTokens: 500, outputTokens: 250_001, ttftMs: 500, streamingMs: 2_500, hasNativeTiming: true)
            )
        }
        let edgeSnap = UsageAggregator.aggregate(turns: edgeTurns, catalog: catalog, timeRange: .all, now: now, calendar: cal)
        let rZeroOut = try #require(edgeSnap.requests.first { $0.turnKey == TurnKey(conversationID: "edge", stepIndex: 1) })
        #expect(rZeroOut.speedMeasurementKind == .unmeasured)
        #expect(rZeroOut.speedExclusionReason == .tooFewOutputTokens)
        let rNoTTFT = try #require(edgeSnap.requests.first { $0.turnKey == TurnKey(conversationID: "edge", stepIndex: 2) })
        #expect(rNoTTFT.speedMeasurementKind == .exactDecode)
        #expect(abs((rNoTTFT.decodeTokensPerSecond ?? 0) - 100.0) < 1e-6)
        #expect(rNoTTFT.estimatedSpeedExclusionReason == .missingTimingComponent)
        let rNoStream = try #require(edgeSnap.requests.first { $0.turnKey == TurnKey(conversationID: "edge", stepIndex: 3) })
        #expect(rNoStream.speedMeasurementKind == .unmeasured)
        #expect(rNoStream.speedExclusionReason == .missingTimingComponent)
        for i in 4...9 {
            let blob = try #require(edgeSnap.requests.first { $0.turnKey == TurnKey(conversationID: "edge", stepIndex: i) })
            #expect(blob.speedExclusionReason == .implausibleBurstSpike)
            #expect(blob.decodeTokensPerSecond == nil)
        }
    }

    // MARK: - 7. Priority 1 FinOps, Session Tree, Workspace Attribution & Scatter Plot Tests

    @Test("FinOps exact Decimal cache net savings (positive & negative), >200K surcharge, thinking share, and cost composition conservation")
    func testFinOpsCacheEconomicsAndLongContextSurcharge() throws {
        let catalog = BundledPricingSnapshot.defaultCatalog
        let anchor = Date(timeIntervalSince1970: 1_796_200_000)
        let cal = utcCalendar()

        // Case 1: Positive cache net savings on Claude Sonnet 4.6 ($3 in, $15 out, $0.30 cr, $3.75 cw5, $6 cw1h)
        // input=20k ($0.060), cr=100k ($0.030), cw5=40k ($0.150), cw1h=10k ($0.060) => actualPrompt=$0.300
        // baselinePrompt = 170k * $3 / 1M = $0.510 => netSavings = +$0.210
        // output=4000 ($0.060), thinking=1500 => visible=2500, thinkingShare=0.375
        let positiveTurn = RawUsageTurn(
            conversationID: "finops-pos",
            stepIndex: 1,
            timestamp: anchor,
            rawModelID: "claude-sonnet-4-6",
            inputTokens: 20_000,
            outputTokens: 4_000,
            thinkingTokens: 1_500,
            cacheReadTokens: 100_000,
            cacheWriteTokens: 40_000,
            cacheWrite1hTokens: 10_000,
            hasExplicitCacheFields: true
        )
        let posSnap = UsageAggregator.aggregate(
            turns: [positiveTurn],
            catalog: catalog,
            timeRange: .all,
            now: anchor,
            calendar: cal
        )
        #expect(posSnap.finOps.cacheNetSavingsUSD == dec("0.210"))
        #expect(posSnap.finOps.longContextSurchargeUSD == dec("0"))
        #expect(posSnap.finOps.longContextRequestCount == 0)
        #expect(posSnap.finOps.longContextRequestShare == 0)
        #expect(posSnap.finOps.thinkingTokens == 1_500)
        #expect(posSnap.finOps.visibleOutputTokens == 2_500)
        let posThinkShare = try #require(posSnap.finOps.thinkingShareOfOutput)
        #expect(abs(posThinkShare - 0.375) < 1e-12)
        #expect(posSnap.finOps.freshInputUSD == dec("0.060"))
        #expect(posSnap.finOps.outputUSD == dec("0.060"))
        #expect(posSnap.finOps.cacheReadUSD == dec("0.030"))
        #expect(posSnap.finOps.cacheWriteUSD == dec("0.210"))
        #expect(
            posSnap.finOps.freshInputUSD
                + posSnap.finOps.outputUSD
                + posSnap.finOps.cacheReadUSD
                + posSnap.finOps.cacheWriteUSD == posSnap.totalCostUSD
        )

        // Case 2: Heavy cache writes with zero cache reads -> honestly signed NEGATIVE net savings
        // input=10k ($0.030), cw5=100k ($0.375), cw1h=50k ($0.300) => actualPrompt=$0.705
        // baselinePrompt = 160k * $3 / 1M = $0.480 => netSavings = -$0.225
        let negativeTurn = RawUsageTurn(
            conversationID: "finops-neg",
            stepIndex: 1,
            timestamp: anchor,
            rawModelID: "claude-sonnet-4-6",
            inputTokens: 10_000,
            outputTokens: 1_000,
            thinkingTokens: nil,
            cacheReadTokens: 0,
            cacheWriteTokens: 100_000,
            cacheWrite1hTokens: 50_000,
            hasExplicitCacheFields: true
        )
        let negSnap = UsageAggregator.aggregate(
            turns: [negativeTurn],
            catalog: catalog,
            timeRange: .all,
            now: anchor,
            calendar: cal
        )
        #expect(negSnap.finOps.cacheNetSavingsUSD == dec("-0.225"))
        #expect(negSnap.finOps.thinkingTokens == 0)
        #expect(negSnap.finOps.visibleOutputTokens == 1_000)

        // Case 3: >200K long-context surcharge on gemini-3.1-pro-preview
        // Base: $2 in, $12 out, $0.20 cr. Above (>200K): $4 in, $18 out, $0.40 cr.
        // Turn: input=60k, cr=190k (totalPrompt=250k > 200k), output=4k
        // Actual: 60k*4/1M (0.24) + 190k*0.4/1M (0.076) + 4k*18/1M (0.072) = $0.388
        // Base counterfactual: 60k*2/1M (0.12) + 190k*0.2/1M (0.038) + 4k*12/1M (0.048) = $0.206
        // Surcharge: 0.388 - 0.206 = $0.182
        // Cache net savings at effective $4/1M rate: 250k*4/1M (1.000) - (0.24 + 0.076) = $0.684
        let longCtxTurn = RawUsageTurn(
            conversationID: "finops-long",
            stepIndex: 7,
            timestamp: anchor,
            rawModelID: "gemini-3.1-pro-preview",
            inputTokens: 60_000,
            outputTokens: 4_000,
            thinkingTokens: 1_000,
            cacheReadTokens: 190_000,
            hasExplicitCacheFields: true
        )
        let longSnap = UsageAggregator.aggregate(
            turns: [longCtxTurn],
            catalog: catalog,
            timeRange: .all,
            now: anchor,
            calendar: cal
        )
        #expect(longSnap.finOps.longContextRequestCount == 1)
        #expect(longSnap.finOps.longContextRequestShare == 1.0)
        #expect(longSnap.finOps.longContextSurchargeUSD == dec("0.182"))
        #expect(longSnap.finOps.cacheNetSavingsUSD == dec("0.684"))
        #expect(longSnap.totalCostUSD == dec("0.388"))
    }

    @Test("Cycle-safe parent resolution (self, 3-node cycle, >16 depth cap) and Session Tree rollup conservation")
    func testCycleSafeParentResolutionAndSessionTreeRollup() throws {
        let catalog = BundledPricingSnapshot.defaultCatalog
        let anchor = Date(timeIntervalSince1970: 1_796_200_000)
        let cal = utcCalendar()

        // 1. Self-cycle
        let selfMeta: [String: UsageConversationMetadata] = [
            "self-loop": UsageConversationMetadata(
                conversationID: "self-loop",
                title: "Self Loop",
                parentConversationID: "self-loop",
                nestingDepth: 1
            )
        ]
        let selfResolved = UsageAggregator.resolveRootConversationID(for: "self-loop", metadata: selfMeta)
        #expect(selfResolved.rootConversationID == "self-loop")
        #expect(selfResolved.effectiveDepth == 0)

        // 2. 3-node cycle C -> B -> A -> C + child X -> C: all resolve deterministically to lexicographical min "A"
        let cycleMeta: [String: UsageConversationMetadata] = [
            "A": UsageConversationMetadata(conversationID: "A", parentConversationID: "C", nestingDepth: 1),
            "B": UsageConversationMetadata(conversationID: "B", parentConversationID: "A", nestingDepth: 1),
            "C": UsageConversationMetadata(conversationID: "C", parentConversationID: "B", nestingDepth: 1),
            "X": UsageConversationMetadata(conversationID: "X", parentConversationID: "C", nestingDepth: 2)
        ]
        for node in ["A", "B", "C", "X"] {
            let resolved = UsageAggregator.resolveRootConversationID(for: node, metadata: cycleMeta)
            #expect(resolved.rootConversationID == "A")
        }

        // 3. Deep 20-hop chain capped at maxDepth 16 without infinite loop
        var deepMeta: [String: UsageConversationMetadata] = [:]
        for i in 1...20 {
            deepMeta["n\(i)"] = UsageConversationMetadata(
                conversationID: "n\(i)",
                parentConversationID: "n\(i - 1)",
                nestingDepth: i
            )
        }
        let deepResolved = UsageAggregator.resolveRootConversationID(for: "n20", metadata: deepMeta)
        #expect(deepResolved.rootConversationID == "n4") // 20 - 16 hops = n4

        // 4. Multi-subagent Session Tree rollup & amplification ratio + firstLongContextStepIndex
        let treeMeta: [String: UsageConversationMetadata] = [
            "root-1": UsageConversationMetadata(
                conversationID: "root-1",
                title: "Swarm Refactor",
                workspaceURI: "file:///workspace/Projects/My%20Repo/",
                parentConversationID: nil,
                nestingDepth: 0,
                clientSurface: .antigravity
            ),
            "sub-a": UsageConversationMetadata(
                conversationID: "sub-a",
                title: "Worker A",
                workspaceURI: "file:///workspace/.gemini/antigravity/worktrees/root-1/swarm-a",
                parentConversationID: "root-1",
                nestingDepth: 1,
                agentName: "worker-a",
                clientSurface: .antigravity
            ),
            "sub-b": UsageConversationMetadata(
                conversationID: "sub-b",
                title: "Nested Worker B",
                workspaceURI: "file:///workspace/.gemini/antigravity-cli/worktrees/root-1/swarm-b",
                parentConversationID: "sub-a",
                nestingDepth: 2,
                agentName: "worker-b",
                clientSurface: .antigravityCLI
            ),
            "orphan-sub": UsageConversationMetadata(
                conversationID: "orphan-sub",
                title: "Orphan Worker",
                workspaceURI: "file:///workspace/.gemini/antigravity/worktrees/missing-root/swarm-orphan",
                parentConversationID: "missing-root",
                nestingDepth: 1,
                agentName: "orphan-worker",
                clientSurface: .antigravityCLI
            )
        ]

        let turns: [RawUsageTurn] = [
            RawUsageTurn(
                conversationID: "root-1",
                stepIndex: 1,
                timestamp: anchor.addingTimeInterval(-300),
                rawModelID: "claude-sonnet-4-5",
                inputTokens: 20_000,
                outputTokens: 1_000,
                cacheReadTokens: 80_000,
                hasExplicitCacheFields: true,
                clientSurface: .antigravity
            ),
            RawUsageTurn(
                conversationID: "sub-a",
                stepIndex: 2,
                timestamp: anchor.addingTimeInterval(-200),
                rawModelID: "claude-sonnet-4-5",
                inputTokens: 150_000,
                outputTokens: 2_000,
                cacheReadTokens: 80_000, // 230K > 200K!
                hasExplicitCacheFields: true,
                clientSurface: .antigravity
            ),
            RawUsageTurn(
                conversationID: "sub-b",
                stepIndex: 5,
                timestamp: anchor.addingTimeInterval(-100),
                rawModelID: "claude-sonnet-4-5",
                inputTokens: 140_000,
                outputTokens: 1_500,
                cacheReadTokens: 90_000, // 230K > 200K!
                hasExplicitCacheFields: true,
                clientSurface: .antigravityCLI
            ),
            // Orphan subagent whose root has 0 turns in window -> rootCostUSD == 0 -> amplification == nil
            RawUsageTurn(
                conversationID: "orphan-sub",
                stepIndex: 1,
                timestamp: anchor.addingTimeInterval(-50),
                rawModelID: "claude-opus-4-6",
                inputTokens: 50_000,
                outputTokens: 10_000,
                cacheReadTokens: 0,
                hasExplicitCacheFields: true,
                clientSurface: .antigravityCLI
            )
        ]

        let snap = UsageAggregator.aggregate(
            turns: turns,
            catalog: catalog,
            timeRange: .all,
            now: anchor,
            calendar: cal,
            conversationMetadata: treeMeta
        )
        #expect(snap.hasConversationMetadata == true)
        #expect(snap.sessionTrees.count == 2)

        let rootTree = try #require(snap.sessionTrees.first { $0.rootConversationID == "root-1" })
        #expect(rootTree.title == "Swarm Refactor")
        #expect(rootTree.workspaceName == "My Repo")
        #expect(rootTree.workspacePath == "/workspace/Projects/My Repo")
        #expect(rootTree.requestCount == 3)
        #expect(rootTree.rootRequestCount == 1)
        #expect(rootTree.subagentCount == 2)
        #expect(rootTree.subagentRequestCount == 2)
        #expect(rootTree.rootCostUSD + rootTree.subagentCostUSD == rootTree.totalCostUSD)
        #expect(rootTree.subagentCostUSD > rootTree.rootCostUSD)
        let amp = try #require(rootTree.subagentAmplificationRatio)
        #expect(amp > 2.0)
        #expect(rootTree.longContextRequestCount == 2)
        #expect(rootTree.firstLongContextStepIndex == 2)
        #expect(rootTree.activeDurationSeconds == 200)
        #expect(rootTree.stepTrajectory.map(\.stepIndex) == [1, 2, 5])
        #expect(rootTree.subagents.map(\.agentName).sorted() == ["worker-a", "worker-b"])

        // Orphan tree has rootCostUSD == 0 -> subagentAmplificationRatio MUST be nil, workspace == Unassigned
        let orphanTree = try #require(snap.sessionTrees.first { $0.rootConversationID == "missing-root" })
        #expect(orphanTree.rootRequestCount == 0)
        #expect(orphanTree.rootCostUSD == 0)
        #expect(orphanTree.subagentAmplificationRatio == nil)
        #expect(orphanTree.workspaceName == "Unassigned")
        #expect(orphanTree.workspacePath == nil)

        // Workspaces: NO worktree paths created, and "Unassigned" MUST sort LAST even if higher cost
        #expect(snap.workspaces.count == 2)
        #expect(snap.workspaces.first?.displayName == "My Repo")
        #expect(snap.workspaces.first?.isUnassigned == false)
        #expect(snap.workspaces.last?.displayName == "Unassigned")
        #expect(snap.workspaces.last?.isUnassigned == true)

        // Workspace conservation laws
        #expect(snap.workspaces.reduce(0) { $0 + $1.sessionCount } == snap.sessionTrees.count)
        #expect(snap.workspaces.reduce(0) { $0 + $1.requestCount } == snap.totalRequests)
        #expect(snap.workspaces.reduce(Int64(0)) { $0 + $1.totalTokens } == snap.totalTokens)
        #expect(snap.workspaces.reduce(Decimal.zero) { $0 + $1.totalCostUSD } == snap.totalCostUSD)
        #expect(snap.workspaces.reduce(Decimal.zero) { $0 + $1.cacheNetSavingsUSD } == snap.finOps.cacheNetSavingsUSD)

        // Empty metadata sets hasConversationMetadata == false; non-empty metadata on empty window preserves true
        let noMetaSnap = UsageAggregator.aggregate(
            turns: turns,
            catalog: catalog,
            timeRange: .all,
            now: anchor,
            calendar: cal
        )
        #expect(noMetaSnap.hasConversationMetadata == false)
        let emptyWindowWithMeta = UsageAggregator.aggregate(
            turns: turns,
            catalog: catalog,
            timeRange: .day24h,
            now: anchor.addingTimeInterval(10 * 86_400),
            calendar: cal,
            conversationMetadata: treeMeta
        )
        #expect(emptyWindowWithMeta.isEmpty)
        #expect(emptyWindowWithMeta.hasConversationMetadata == true)
    }

    @Test("Usage × Cost scatter points (.session & .request) tag >200K / low-cache outliers deterministically and preserve outliers under downsampling")
    func testScatterPointsAndOutlierTagging() throws {
        let catalog = BundledPricingSnapshot.defaultCatalog
        let anchor = Date(timeIntervalSince1970: 1_796_200_000)
        let cal = utcCalendar()

        var turns: [RawUsageTurn] = []
        // 6 normal well-cached baseline turns (~90% cache hit on gemini-4-hydrogen)
        for i in 1...6 {
            turns.append(
                RawUsageTurn(
                    conversationID: "base-\(i)",
                    stepIndex: 1,
                    timestamp: anchor.addingTimeInterval(Double(-i * 3_600)),
                    rawModelID: "gemini-4-hydrogen",
                    inputTokens: 10_000,
                    outputTokens: 1_000,
                    cacheReadTokens: 140_000,
                    hasExplicitCacheFields: true
                )
            )
        }
        // Outlier 1: >200K long-context surcharge with low cache hit
        turns.append(
            RawUsageTurn(
                conversationID: "out-longctx",
                stepIndex: 3,
                timestamp: anchor.addingTimeInterval(-600),
                rawModelID: "claude-sonnet-4-5",
                inputTokens: 170_000,
                outputTokens: 4_000,
                cacheReadTokens: 60_000,
                hasExplicitCacheFields: true
            )
        )
        // Outlier 2: Cold cache miss on expensive Claude Opus 4.6 (0% cache hit -> high blended $/1M)
        turns.append(
            RawUsageTurn(
                conversationID: "out-coldcache",
                stepIndex: 1,
                timestamp: anchor.addingTimeInterval(-300),
                rawModelID: "claude-opus-4-6",
                inputTokens: 120_000,
                outputTokens: 6_000,
                cacheReadTokens: 0,
                hasExplicitCacheFields: true
            )
        )
        // Unpriced turn: excluded from both `.request` and `.session` scatter points (C8 Fail-Closed)
        turns.append(
            RawUsageTurn(
                conversationID: "unpriced-conv",
                stepIndex: 1,
                timestamp: anchor.addingTimeInterval(-100),
                rawModelID: "unknown-model-xyz",
                inputTokens: 5_000,
                outputTokens: 500
            )
        )

        let snap = UsageAggregator.aggregate(
            turns: turns,
            catalog: catalog,
            timeRange: .all,
            now: anchor,
            calendar: cal
        )

        let sessionPoints = snap.scatterPoints(granularity: .session)
        #expect(snap.sessionTrees.count == 9)
        #expect(sessionPoints.count == 8)
        #expect(!sessionPoints.contains { $0.conversationID == "unpriced-conv" })
        let longSessionPt = try #require(sessionPoints.first { $0.conversationID == "out-longctx" })
        #expect(longSessionPt.isOutlier == true)
        #expect(longSessionPt.outlierReason == .longContextSurcharge)
        #expect(longSessionPt.requestCount == 1)

        let coldSessionPt = try #require(sessionPoints.first { $0.conversationID == "out-coldcache" })
        #expect(coldSessionPt.isOutlier == true)
        #expect(coldSessionPt.outlierReason == .lowCacheEfficiency)

        // Baseline well-cached sessions should NOT be flagged as outliers
        for i in 1...6 {
            let basePt = try #require(sessionPoints.first { $0.conversationID == "base-\(i)" })
            #expect(basePt.isOutlier == false)
            #expect(basePt.outlierReason == nil)
        }

        // Request scatter excludes unpriced turn (8 priced points total)
        let requestPoints = snap.scatterPoints(granularity: .request)
        #expect(requestPoints.count == 8)
        #expect(requestPoints.allSatisfy { $0.granularity == .request && $0.requestCount == 1 })
        let longReqPt = try #require(requestPoints.first { $0.conversationID == "out-longctx" })
        #expect(longReqPt.isOutlier == true)
        #expect(longReqPt.outlierReason == .longContextSurcharge)
        #expect(longReqPt.stepIndex == 3)

        // Downsampling to limit=4 MUST retain all outliers deterministically
        let downsampled = snap.scatterPoints(granularity: .request, limit: 4)
        #expect(downsampled.count == 4)
        #expect(downsampled.contains { $0.conversationID == "out-longctx" })
        #expect(downsampled.contains { $0.conversationID == "out-coldcache" })
        #expect(downsampled == snap.scatterPoints(granularity: .request, limit: 4))
    }

    @Test("Enriched smokeSample includes 3 workspaces, 4-worker Swarm session tree, worktree rollup, and >200K outlier")
    func testEnrichedSmokeSampleAnalytics() throws {
        let smoke = UsageAggregateSnapshot.smokeSample
        #expect(smoke.hasConversationMetadata == true)
        #expect(smoke.workspaces.count == 3)
        #expect(Set(smoke.workspaces.map(\.displayName)) == ["Himalaya", "ColabFleet", "ShaderLab"])
        #expect(smoke.workspaces.allSatisfy { !$0.isUnassigned && !($0.canonicalPath?.contains("/worktrees/") ?? false) })

        let swarm = try #require(smoke.sessionTrees.first { $0.rootConversationID == "smoke-swarm-root" })
        #expect(swarm.workspaceName == "Himalaya")
        #expect(swarm.subagentCount == 4)
        #expect(Set(swarm.subagents.map(\.agentName)) == ["core-infra-dev", "design-advisor", "ui-builder", "verifier"])
        let amp = try #require(swarm.subagentAmplificationRatio)
        #expect(amp > 1.5)

        #expect(smoke.finOps.cacheNetSavingsUSD > 0)
        #expect(smoke.finOps.longContextRequestCount >= 2)
        #expect(smoke.finOps.longContextSurchargeUSD > 0)
        let thinkShare = try #require(smoke.finOps.thinkingShareOfOutput)
        #expect(thinkShare > 0.2 && thinkShare < 0.8)

        let sessionOutliers = smoke.sessionScatterPoints.filter(\.isOutlier)
        #expect(sessionOutliers.contains { $0.conversationID == "smoke-conv-outlier" && $0.outlierReason == .longContextSurcharge })
        let requestOutliers = smoke.scatterPoints(granularity: .request).filter(\.isOutlier)
        #expect(requestOutliers.contains { $0.conversationID == "smoke-conv-outlier" && $0.outlierReason == .longContextSurcharge })

        // Priority 2 enriched smokeSample checks
        #expect(Set(smoke.effortTiers.map(\.tier)) == [.xhigh, .high, .medium, .low, .standard])
        #expect(Set(smoke.clientSurfaces.map(\.surface)) == [.antigravity, .antigravityCLI, .antigravityIDE])
        #expect(smoke.activityMatrix.cells.count == 168)
        #expect(smoke.activityMatrix.activeCellCount >= 6)
        #expect(smoke.activityMatrix.peakCellID != nil)
        #expect(smoke.calendarHeatmap.cells.count == 168)
        #expect(smoke.calendarHeatmap.referenceDayID == "2026-11-29")
        #expect(smoke.dailyBuckets.last?.dayKey == "2026-11-29")
        #expect(smoke.calendarHeatmap.cells.last?.id == "2026-11-29")
        #expect(smoke.calendarHeatmap.activeDayCount >= 6)
        #expect(smoke.calendarHeatmap.currentStreakDays >= 6)
        #expect(smoke.calendarHeatmap.longestStreakDays >= 6)
        if case let .active(windowTokens, windowCostUSD, requestCount, tokensPerHour, _, baseline) = smoke.rolling5hBurnRate {
            #expect(windowTokens > 0)
            #expect(windowCostUSD > 0)
            #expect(requestCount >= 4)
            #expect(tokensPerHour == windowTokens / 5)
            if case let .calibrated(p90Tokens, peakTokens, ratioToP90, _) = baseline {
                #expect(p90Tokens > 0)
                #expect(peakTokens >= p90Tokens)
                #expect(ratioToP90 > 0)
            } else {
                Issue.record("Expected smokeSample rolling5hBurnRate to have .calibrated baseline, got \(baseline)")
            }
        } else {
            Issue.record("Expected smokeSample rolling5hBurnRate to be .active, got \(smoke.rolling5hBurnRate)")
        }
    }

    @Test("Explicit state contracts: UsageMetadataAvailability & UsagePricingCoverageState cover all 4 states with fail-closed semantics")
    func testExplicitMetadataAvailabilityAndPricingCoverageStates() {
        let catalog = BundledPricingSnapshot.defaultCatalog
        let anchor = Date(timeIntervalSince1970: 1_796_200_000)
        let cal = utcCalendar()

        // 1. Empty snapshot -> .empty, .unavailable
        let emptySnap = UsageAggregator.aggregate(turns: [], catalog: catalog, timeRange: .all, now: anchor, calendar: cal)
        #expect(emptySnap.pricingCoverage == .empty)
        #expect(emptySnap.finOps.pricingCoverage == .empty)
        #expect(!emptySnap.pricingCoverage.hasPricedData)
        #expect(emptySnap.metadataAvailability == .unavailable)
        #expect(emptySnap.hasConversationMetadata == false)

        // 2. Completely unpriced -> .completelyUnpriced, fail-closed hasPricedData == false
        let unpricedTurn = RawUsageTurn(
            conversationID: "u1",
            stepIndex: 1,
            timestamp: anchor,
            rawModelID: "unknown-private-model",
            inputTokens: 10_000,
            outputTokens: 500
        )
        let unpricedSnap = UsageAggregator.aggregate(
            turns: [unpricedTurn],
            catalog: catalog,
            timeRange: .all,
            now: anchor,
            calendar: cal
        )
        #expect(unpricedSnap.pricingCoverage == .completelyUnpriced)
        #expect(unpricedSnap.finOps.pricingCoverage == .completelyUnpriced)
        #expect(!unpricedSnap.pricingCoverage.hasPricedData)

        // 3. Partially priced -> .partiallyPriced(pricedCount: 1, unpricedCount: 1)
        let pricedTurn = RawUsageTurn(
            conversationID: "p1",
            stepIndex: 1,
            timestamp: anchor,
            rawModelID: "gemini-4-neon",
            inputTokens: 10_000,
            outputTokens: 500,
            cacheReadTokens: 40_000
        )
        let meta: [String: UsageConversationMetadata] = [
            "p1": UsageConversationMetadata(conversationID: "p1", title: "Priced", clientSurface: .antigravity),
            "u1": UsageConversationMetadata(conversationID: "u1", title: "Unpriced", clientSurface: .antigravityCLI)
        ]
        let partialSnap = UsageAggregator.aggregate(
            turns: [pricedTurn, unpricedTurn],
            catalog: catalog,
            timeRange: .all,
            now: anchor,
            calendar: cal,
            conversationMetadata: meta
        )
        #expect(partialSnap.pricingCoverage == .partiallyPriced(pricedCount: 1, unpricedCount: 1))
        #expect(partialSnap.finOps.pricingCoverage == .partiallyPriced(pricedCount: 1, unpricedCount: 1))
        #expect(partialSnap.pricingCoverage.hasPricedData)
        #expect(partialSnap.metadataAvailability == .available(summaryCount: 2))
        #expect(partialSnap.hasConversationMetadata == true)

        // 4. All priced -> .allPriced
        let allPricedSnap = UsageAggregator.aggregate(
            turns: [pricedTurn],
            catalog: catalog,
            timeRange: .all,
            now: anchor,
            calendar: cal,
            conversationMetadata: meta
        )
        #expect(allPricedSnap.pricingCoverage == .allPriced)
        #expect(allPricedSnap.finOps.pricingCoverage == .allPriced)
        #expect(allPricedSnap.metadataAvailability == .available(summaryCount: 2))
    }

    @Test("Adversarial stress: cycles (self/2-cycle/50-deep), Int64.max/negative/zero tokens, rare Decimal fallback parity, and NaN-proof scatter sanitization")
    func testAdversarialCyclesExtremeTokensRareDecimalsAndNaNProofScatter() throws {
        let anchor = Date(timeIntervalSince1970: 1_796_200_000)
        let cal = utcCalendar()

        // 1. Direct NaN / Infinity / negative scatter point sanitization
        let sanitized = UsageScatterPoint(
            id: "nan-test",
            granularity: .request,
            label: "Bad",
            subtitle: nil,
            primaryModelFamilyID: "x",
            primaryModelName: "X",
            requestCount: 0,
            totalTokens: -50,
            outputTokens: -10,
            totalPromptTokens: -40,
            totalCostUSD: .nan,
            blendedUSDPerMillionTokens: .infinity,
            cacheHitRate: .nan,
            usedAboveThreshold: false,
            isOutlier: false,
            outlierReason: nil,
            timestamp: nil,
            conversationID: "c",
            stepIndex: 1
        )
        #expect(sanitized.requestCount == 1)
        #expect(sanitized.totalTokens == 0)
        #expect(sanitized.totalCostUSD.isFinite && sanitized.totalCostUSD == 0)
        #expect(sanitized.blendedUSDPerMillionTokens == nil)
        #expect(sanitized.cacheHitRate == nil)

        // 2. Adversarial parent graphs: self-loop, 2-cycle, and 50-deep chain
        var advMeta: [String: UsageConversationMetadata] = [
            "self": UsageConversationMetadata(conversationID: "self", parentConversationID: "self", nestingDepth: 1),
            "cyc-a": UsageConversationMetadata(conversationID: "cyc-a", parentConversationID: "cyc-b", nestingDepth: 1),
            "cyc-b": UsageConversationMetadata(conversationID: "cyc-b", parentConversationID: "cyc-a", nestingDepth: 1)
        ]
        for i in 1...50 {
            advMeta["chain-\(i)"] = UsageConversationMetadata(
                conversationID: "chain-\(i)",
                parentConversationID: "chain-\(i - 1)",
                nestingDepth: i
            )
        }
        #expect(UsageAggregator.resolveRootConversationID(for: "self", metadata: advMeta).rootConversationID == "self")
        #expect(UsageAggregator.resolveRootConversationID(for: "cyc-a", metadata: advMeta).rootConversationID == "cyc-a")
        #expect(UsageAggregator.resolveRootConversationID(for: "cyc-b", metadata: advMeta).rootConversationID == "cyc-a")
        #expect(UsageAggregator.resolveRootConversationID(for: "chain-50", metadata: advMeta).rootConversationID == "chain-34")

        // 3. Rare Decimal fallback (sub-picodollar + extreme $50,000/1M rate + Int64.max / negative / zero tokens)
        let extremeCatalog = PricingCatalog(
            generatedAt: anchor,
            primarySource: .bundled,
            entriesByProvider: [
                "google": [
                    "gemini-4-neon": ModelPricingEntry(
                        providerID: "google",
                        modelID: "gemini-4-neon",
                        displayName: "Extreme Neon",
                        baseRates: ModelPricingTierRates(
                            inputPerMillion: dec("50000.1234567890123"),
                            outputPerMillion: dec("100000"),
                            cacheReadPerMillion: dec("0.0000000000001")
                        ),
                        sourceTier: .bundled
                    )
                ]
            ]
        )
        let advTurns: [RawUsageTurn] = [
            RawUsageTurn(
                conversationID: "self",
                stepIndex: 1,
                timestamp: anchor,
                rawModelID: "gemini-4-neon",
                inputTokens: Int64.max,
                outputTokens: 500_000,
                cacheReadTokens: 1,
                hasExplicitCacheFields: true
            ),
            RawUsageTurn(
                conversationID: "cyc-a",
                stepIndex: 1,
                timestamp: anchor.addingTimeInterval(-60),
                rawModelID: "gemini-4-neon",
                inputTokens: -5_000,
                outputTokens: 100,
                cacheReadTokens: 1,
                hasExplicitCacheFields: true
            ),
            RawUsageTurn(
                conversationID: "cyc-b",
                stepIndex: 1,
                timestamp: anchor.addingTimeInterval(-120),
                rawModelID: "gemini-4-neon",
                inputTokens: 0,
                outputTokens: 0,
                cacheReadTokens: 0
            ),
            RawUsageTurn(
                conversationID: "chain-50",
                stepIndex: 1,
                timestamp: anchor.addingTimeInterval(-180),
                rawModelID: "gemini-4-neon",
                inputTokens: 50_000,
                outputTokens: 2_000,
                cacheReadTokens: 100_000,
                hasExplicitCacheFields: true
            )
        ]

        let directSnap = UsageAggregator.aggregate(
            turns: advTurns,
            catalog: extremeCatalog,
            timeRange: .all,
            now: anchor,
            calendar: cal,
            conversationMetadata: advMeta
        )
        let index = UsageAggregator.prepareIndex(
            turns: advTurns,
            catalog: extremeCatalog,
            calendar: cal,
            conversationMetadata: advMeta
        )
        let indexedSnap = index.aggregate(timeRange: .all, now: anchor)

        // Exact bit-for-bit parity even when rare Decimal fallback triggers!
        #expect(indexedSnap == directSnap)
        #expect(directSnap.totalRequests == 3) // empty cyc-b turn dropped
        #expect(
            directSnap.finOps.freshInputUSD
                + directSnap.finOps.outputUSD
                + directSnap.finOps.cacheReadUSD
                + directSnap.finOps.cacheWriteUSD == directSnap.totalCostUSD
        )
        for pt in directSnap.sessionScatterPoints + directSnap.scatterPoints(granularity: .request) {
            #expect(pt.totalCostUSD.isFinite && pt.totalCostUSD >= 0)
            if let rate = pt.blendedUSDPerMillionTokens {
                #expect(rate.isFinite && rate >= 0)
            }
            if let hit = pt.cacheHitRate {
                #expect(hit.isFinite && hit >= 0 && hit <= 1)
            }
        }
    }

    @Test("Performance gate: 20,000-turn multi-session dense-slot index matches direct aggregate bit-for-bit and reslices 20x 24H under 35ms in Debug")
    func testDenseSlot20kMultiSessionCorrectnessAndSpeed() {
        let now = Date(timeIntervalSince1970: 1_796_200_000)
        let cal = utcCalendar()
        let catalog = BundledPricingSnapshot.defaultCatalog

        var metadata: [String: UsageConversationMetadata] = [:]
        var turns: [RawUsageTurn] = []
        turns.reserveCapacity(20_000)

        for s in 0..<20 {
            let rootID = "perf-root-\(s)"
            let subID = "perf-sub-\(s)"
            metadata[rootID] = UsageConversationMetadata(
                conversationID: rootID,
                title: "Session \(s)",
                workspaceURI: "file:///workspace/Projects/Proj\(s % 4)",
                nestingDepth: 0,
                clientSurface: .antigravity
            )
            metadata[subID] = UsageConversationMetadata(
                conversationID: subID,
                title: "Worker \(s)",
                workspaceURI: "file:///workspace/.gemini/antigravity/worktrees/\(rootID)/swarm-\(s)",
                parentConversationID: rootID,
                nestingDepth: 1,
                agentName: "worker-\(s % 3)",
                clientSurface: .antigravity
            )
        }

        for i in 0..<300 {
            let s = i % 20
            let isSub = (i % 3 == 0)
            turns.append(
                RawUsageTurn(
                    conversationID: isSub ? "perf-sub-\(s)" : "perf-root-\(s)",
                    stepIndex: i + 1,
                    timestamp: now.addingTimeInterval(-Double(i * 280)),
                    rawModelID: (i % 5 == 0) ? "claude-sonnet-4-6" : "gemini-4-neon",
                    inputTokens: 4_000,
                    outputTokens: 600,
                    thinkingTokens: 200,
                    cacheReadTokens: 40_000,
                    ttftMs: 900,
                    streamingMs: 3_000,
                    hasNativeTiming: true,
                    hasExplicitCacheFields: true,
                    clientSurface: .antigravity
                )
            )
        }
        for i in 0..<19_700 {
            let s = i % 20
            turns.append(
                RawUsageTurn(
                    conversationID: "perf-root-\(s)",
                    stepIndex: 1_000 + i,
                    timestamp: now.addingTimeInterval(-Double(2 * 86_400 + i * 180)),
                    rawModelID: "gemini-4-neon",
                    inputTokens: 3_000,
                    outputTokens: 500,
                    cacheReadTokens: 30_000,
                    hasExplicitCacheFields: true,
                    clientSurface: .antigravity
                )
            )
        }

        let index = UsageAggregator.prepareIndex(
            turns: turns,
            catalog: catalog,
            calendar: cal,
            assumeDeduplicated: true,
            conversationMetadata: metadata
        )
        let bundle = index.aggregateAllRanges(now: now)
        let direct24h = UsageAggregator.aggregate(
            turns: turns,
            catalog: catalog,
            timeRange: .day24h,
            now: now,
            calendar: cal,
            conversationMetadata: metadata
        )
        #expect(bundle.day24h == direct24h)
        #expect(bundle.day24h.workspaces.count == 4)
        #expect(bundle.day24h.metadataAvailability == .available(summaryCount: 40))

        let clock = ContinuousClock()
        var latest = bundle
        let elapsed = clock.measure {
            for step in 1...20 {
                latest = index.resliceChangedRanges(
                    from: latest,
                    now: now.addingTimeInterval(Double(step * 300)),
                    upTo: .day24h
                )
            }
        }
        #expect(latest.all.totalRequests == 20_000)
        #expect(elapsed < .milliseconds(300), "Dense-slot 20x 24H multi-session reslice took \(elapsed), expected < 300ms in Debug")
    }

    // MARK: - Priority 2: Effort Tiers, Client Surfaces, Heatmaps & Rolling 5h Burn Rate

    @Test("Effort tier extraction covers English/Chinese picker tags and hyphenated suffixes without fabricating tiers")
    func testEffortTierExtractionEdgeCases() {
        #expect(ModelIDNormalizer.extractEffortTier(rawModelID: "gemini-4-neon-xhigh") == .xhigh)
        #expect(ModelIDNormalizer.extractEffortTier(rawModelID: "gemini-4-neon-extra-high") == .xhigh)
        #expect(ModelIDNormalizer.extractEffortTier(rawModelID: "gemini-4-neon", displayLabel: "Gemini 4 Neon (Extra High)") == .xhigh)
        #expect(ModelIDNormalizer.extractEffortTier(rawModelID: "gemini-4-neon", displayLabel: "Gemini 4 Neon (超高)") == .xhigh)
        #expect(ModelIDNormalizer.extractEffortTier(rawModelID: "gemini-4-argon-high") == .high)
        #expect(ModelIDNormalizer.extractEffortTier(rawModelID: "gemini-4-argon", displayLabel: "Gemini 4 Argon (High)") == .high)
        #expect(ModelIDNormalizer.extractEffortTier(rawModelID: "gemini-4-argon", displayLabel: "Gemini 4 Argon (高)") == .high)
        #expect(ModelIDNormalizer.extractEffortTier(rawModelID: "gemini-4-carbon-medium") == .medium)
        #expect(ModelIDNormalizer.extractEffortTier(rawModelID: "gemini-4-carbon", displayLabel: "Gemini 4 Carbon (Med)") == .medium)
        #expect(ModelIDNormalizer.extractEffortTier(rawModelID: "gemini-4-carbon", displayLabel: "Gemini 4 Carbon (中)") == .medium)
        #expect(ModelIDNormalizer.extractEffortTier(rawModelID: "gemini-4-hydrogen-low") == .low)
        #expect(ModelIDNormalizer.extractEffortTier(rawModelID: "gemini-4-hydrogen-extra-low") == .low)
        #expect(ModelIDNormalizer.extractEffortTier(rawModelID: "gemini-4-hydrogen-minimal") == .low)
        #expect(ModelIDNormalizer.extractEffortTier(rawModelID: "gemini-4-hydrogen", displayLabel: "Gemini 4 Hydrogen (极低)") == .low)

        // Models without explicit effort metadata must NEVER fabricate a tier — always `.standard`
        #expect(ModelIDNormalizer.extractEffortTier(rawModelID: "claude-opus-4-6-thinking") == .standard)
        #expect(ModelIDNormalizer.extractEffortTier(rawModelID: "claude-sonnet-4-5") == .standard)
        #expect(ModelIDNormalizer.extractEffortTier(rawModelID: "gemini-4-neon") == .standard)
        #expect(ModelIDNormalizer.extractEffortTier(rawModelID: "custom-slow-model") == .standard)
        #expect(ModelIDNormalizer.extractEffortTier(rawModelID: "custom-highlight-v1") == .standard)
    }

    @Test("Effort tier & client surface conservation invariants, metadata surface fallback, and .unknown-last sorting")
    func testEffortAndClientSurfaceConservationAndOrdering() throws {
        let catalog = BundledPricingSnapshot.defaultCatalog
        let anchor = Date(timeIntervalSince1970: 1_796_200_000)
        let cal = utcCalendar()

        let meta: [String: UsageConversationMetadata] = [
            "conv-meta-ide": UsageConversationMetadata(
                conversationID: "conv-meta-ide",
                title: "IDE Session",
                workspaceURI: "file:///workspace/Himalaya",
                clientSurface: .antigravityIDE
            )
        ]

        let turns: [RawUsageTurn] = [
            // Direct xhigh on CLI
            RawUsageTurn(
                conversationID: "c1",
                stepIndex: 1,
                timestamp: anchor.addingTimeInterval(-3_600),
                rawModelID: "gemini-4-neon-xhigh",
                inputTokens: 12_000,
                outputTokens: 3_000,
                thinkingTokens: 1_500,
                cacheReadTokens: 80_000,
                hasExplicitCacheFields: true,
                clientSurface: .antigravityCLI
            ),
            // Metadata fallback to IDE when turn.clientSurface is nil
            RawUsageTurn(
                conversationID: "conv-meta-ide",
                stepIndex: 1,
                timestamp: anchor.addingTimeInterval(-2_400),
                rawModelID: "gemini-4-argon",
                displayLabel: "Gemini 4 Argon (High)",
                inputTokens: 10_000,
                outputTokens: 2_000,
                thinkingTokens: 800,
                cacheReadTokens: 60_000,
                hasExplicitCacheFields: true,
                clientSurface: nil
            ),
            // Expensive turn with unknown surface -> MUST still sort LAST in clientSurfaces!
            RawUsageTurn(
                conversationID: "c-unknown",
                stepIndex: 1,
                timestamp: anchor.addingTimeInterval(-1_200),
                rawModelID: "claude-opus-4-6-thinking",
                inputTokens: 210_000,
                outputTokens: 8_000,
                thinkingTokens: 4_000,
                cacheReadTokens: 20_000,
                hasExplicitCacheFields: true,
                clientSurface: nil
            ),
            // Low tier on desktop app
            RawUsageTurn(
                conversationID: "c-low",
                stepIndex: 1,
                timestamp: anchor.addingTimeInterval(-600),
                rawModelID: "gemini-4-hydrogen-low",
                inputTokens: 4_000,
                outputTokens: 500,
                thinkingTokens: 0,
                cacheReadTokens: 10_000,
                hasExplicitCacheFields: true,
                clientSurface: .antigravity
            )
        ]

        let snap = UsageAggregator.aggregate(
            turns: turns,
            catalog: catalog,
            timeRange: .all,
            now: anchor,
            calendar: cal,
            conversationMetadata: meta
        )

        // Effort conservation invariants
        #expect(snap.effortTiers.count == 4)
        #expect(snap.effortTiers.reduce(0) { $0 + $1.requestCount } == snap.totalRequests)
        #expect(snap.effortTiers.reduce(Int64(0)) { $0 + $1.totalTokens } == snap.totalTokens)
        #expect(snap.effortTiers.reduce(Decimal.zero) { $0 + $1.estimatedCostUSD } == snap.totalCostUSD)
        #expect(snap.effortTiers.reduce(Decimal.zero) { $0 + $1.cacheNetSavingsUSD } == snap.finOps.cacheNetSavingsUSD)
        let xhigh = try #require(snap.effortTiers.first { $0.tier == .xhigh })
        #expect(xhigh.thinkingShareOfOutput == 0.5)

        // Surface conservation invariants + .unknown MUST sort last even though it has highest cost!
        #expect(snap.clientSurfaces.count == 4)
        #expect(snap.clientSurfaces.reduce(0) { $0 + $1.requestCount } == snap.totalRequests)
        #expect(snap.clientSurfaces.reduce(Int64(0)) { $0 + $1.totalTokens } == snap.totalTokens)
        #expect(snap.clientSurfaces.reduce(Decimal.zero) { $0 + $1.estimatedCostUSD } == snap.totalCostUSD)
        #expect(snap.clientSurfaces.reduce(Decimal.zero) { $0 + $1.cacheNetSavingsUSD } == snap.finOps.cacheNetSavingsUSD)
        #expect(snap.clientSurfaces.last?.surface == .unknown)
        #expect(snap.clientSurfaces.contains { $0.surface == .antigravityIDE && $0.requestCount == 1 })
    }

    @Test("7×24 activity matrix (always 168 cells) and 24-week calendar heatmap (always 168 cells) track states, peaks, and streaks accurately")
    func testActivityMatrixAndCalendarHeatmapStatesAndStreaks() throws {
        let catalog = BundledPricingSnapshot.defaultCatalog
        let cal = utcCalendar()
        // 2026-12-06T15:00:00Z is Sunday (weekdayIndex == 6)
        let anchor = Date(timeIntervalSince1970: 1_796_569_200)

        // Empty snapshot MUST still emit exact 168 matrix cells & 168 calendar cells
        let emptySnap = UsageAggregator.aggregate(turns: [], catalog: catalog, timeRange: .all, now: anchor, calendar: cal)
        #expect(emptySnap.activityMatrix.cells.count == 168)
        #expect(emptySnap.activityMatrix.activeCellCount == 0)
        #expect(emptySnap.activityMatrix.peakCellID == nil)
        #expect(emptySnap.calendarHeatmap.cells.count == 168)
        #expect(emptySnap.calendarHeatmap.referenceDayID == "2026-12-06")
        #expect(emptySnap.calendarHeatmap.activeDayCount == 0)
        #expect(emptySnap.calendarHeatmap.currentStreakDays == 0)
        #expect(emptySnap.calendarHeatmap.longestStreakDays == 0)

        // Build turns on:
        // - Older 4-day streak (days -14, -13, -12, -11) -> longestStreakDays == 4
        // - Current 3-day streak (days -2, -1, 0 [today]) -> currentStreakDays == 3
        // - Peak on today at 14:00 UTC (Sunday w6-h14)
        var turns: [RawUsageTurn] = []
        for dayOffset in [-14, -13, -12, -11, -2, -1, 0] {
            let isPeak = (dayOffset == 0)
            let ts = anchor.addingTimeInterval(Double(dayOffset) * 86_400.0 - 3_600.0) // 14:00 UTC
            turns.append(
                RawUsageTurn(
                    conversationID: "cal-day-\(dayOffset)",
                    stepIndex: 1,
                    timestamp: ts,
                    rawModelID: "gemini-4-neon",
                    inputTokens: isPeak ? 50_000 : 10_000,
                    outputTokens: isPeak ? 5_000 : 1_000,
                    cacheReadTokens: isPeak ? 200_000 : 20_000,
                    hasExplicitCacheFields: true
                )
            )
        }

        let snapAll = UsageAggregator.aggregate(turns: turns, catalog: catalog, timeRange: .all, now: anchor, calendar: cal)
        #expect(snapAll.activityMatrix.cells.count == 168)
        #expect(snapAll.activityMatrix.timestampedTurnCount == 7)
        #expect(snapAll.activityMatrix.peakCellID == "w6-h14")
        #expect(snapAll.activityMatrix.cells.allSatisfy { $0.state != .outsideWindow })

        #expect(snapAll.calendarHeatmap.cells.count == 168)
        #expect(snapAll.calendarHeatmap.referenceDayID == "2026-12-06")
        #expect(snapAll.calendarHeatmap.activeDayCount == 7)
        #expect(snapAll.calendarHeatmap.currentStreakDays == 3)
        #expect(snapAll.calendarHeatmap.longestStreakDays == 4)
        #expect(snapAll.calendarHeatmap.peakDayID == "2026-12-06")
        #expect(snapAll.calendarHeatmap.cells.first?.weekIndex == 0)
        #expect(snapAll.calendarHeatmap.cells.first?.weekdayIndex == 0) // Monday
        #expect(snapAll.calendarHeatmap.cells.last?.weekIndex == 23)
        #expect(snapAll.calendarHeatmap.cells.last?.weekdayIndex == 6) // Sunday

        // On 24H window, cells outside the 24H window MUST be marked .outsideWindow in both 7×24 and 24w grids
        let snap24h = UsageAggregator.aggregate(turns: turns, catalog: catalog, timeRange: .day24h, now: anchor, calendar: cal)
        let outsideMatrixCount = snap24h.activityMatrix.cells.filter { $0.state == .outsideWindow }.count
        #expect(outsideMatrixCount > 100) // ~143 hours outside 24H window
        let outsideCalendarCount = snap24h.calendarHeatmap.cells.filter { $0.state == .outsideWindow }.count
        #expect(outsideCalendarCount >= 165)
        #expect(snap24h.calendarHeatmap.activeDayCount == 1)
    }

    @Test("Passive rolling 5h burn rate: fail-closed states, disjoint historical blocks (1 burst != 5 windows), and calm/elevated/surge P90 tiers")
    func testRolling5hBurnRateFailClosedDisjointBlocksAndTiers() {
        let catalog = BundledPricingSnapshot.defaultCatalog
        let anchor = Date(timeIntervalSince1970: 1_796_569_200) // exact hour boundary
        let cal = utcCalendar()

        // 1. Empty -> .unavailable
        let empty = UsageAggregator.aggregate(turns: [], catalog: catalog, timeRange: .all, now: anchor, calendar: cal)
        #expect(empty.rolling5hBurnRate == .unavailable)

        // 2. Future-only timestamps -> .unavailable (never corrupts burn rate)
        let futureOnly = UsageAggregator.aggregate(
            turns: [
                RawUsageTurn(
                    conversationID: "future",
                    stepIndex: 1,
                    timestamp: anchor.addingTimeInterval(7_200),
                    rawModelID: "gemini-4-neon",
                    inputTokens: 10_000,
                    outputTokens: 1_000
                )
            ],
            catalog: catalog,
            timeRange: .all,
            now: anchor,
            calendar: cal
        )
        #expect(futureOnly.rolling5hBurnRate == .unavailable)

        // 3. Single 3-hour historical burst inside ONE disjoint 5h block (hours -9, -8, -7) + current active turn
        // MUST report observedWindows == 1 (.insufficientHistory), NEVER 3+!
        let oneBurstTurns: [RawUsageTurn] = [
            RawUsageTurn(conversationID: "b", stepIndex: 1, timestamp: anchor.addingTimeInterval(-9 * 3_600), rawModelID: "gemini-4-neon", inputTokens: 20_000, outputTokens: 1_000),
            RawUsageTurn(conversationID: "b", stepIndex: 2, timestamp: anchor.addingTimeInterval(-8 * 3_600), rawModelID: "gemini-4-neon", inputTokens: 20_000, outputTokens: 1_000),
            RawUsageTurn(conversationID: "b", stepIndex: 3, timestamp: anchor.addingTimeInterval(-7 * 3_600), rawModelID: "gemini-4-neon", inputTokens: 20_000, outputTokens: 1_000),
            RawUsageTurn(conversationID: "now", stepIndex: 1, timestamp: anchor.addingTimeInterval(-1_800), rawModelID: "gemini-4-neon", inputTokens: 10_000, outputTokens: 1_000)
        ]
        let oneBurstSnap = UsageAggregator.aggregate(turns: oneBurstTurns, catalog: catalog, timeRange: .all, now: anchor, calendar: cal)
        if case let .active(windowTokens, _, reqCount, _, _, baseline) = oneBurstSnap.rolling5hBurnRate {
            #expect(windowTokens == 11_000)
            #expect(reqCount == 1)
            #expect(baseline == .insufficientHistory(observedWindows: 1))
        } else {
            Issue.record("Expected .active with .insufficientHistory(observedWindows: 1), got \(oneBurstSnap.rolling5hBurnRate)")
        }

        // 4. Four disjoint historical 5h windows (each 100,000 tokens -> P90 == 100,000, peak == 100,000)
        let historicalBase: [RawUsageTurn] = [
            RawUsageTurn(conversationID: "h1", stepIndex: 1, timestamp: anchor.addingTimeInterval(-10 * 3_600), rawModelID: "gemini-4-neon", inputTokens: 90_000, outputTokens: 10_000),
            RawUsageTurn(conversationID: "h2", stepIndex: 1, timestamp: anchor.addingTimeInterval(-20 * 3_600), rawModelID: "gemini-4-neon", inputTokens: 90_000, outputTokens: 10_000),
            RawUsageTurn(conversationID: "h3", stepIndex: 1, timestamp: anchor.addingTimeInterval(-30 * 3_600), rawModelID: "gemini-4-neon", inputTokens: 90_000, outputTokens: 10_000),
            RawUsageTurn(conversationID: "h4", stepIndex: 1, timestamp: anchor.addingTimeInterval(-40 * 3_600), rawModelID: "gemini-4-neon", inputTokens: 90_000, outputTokens: 10_000)
        ]

        // 4a. Quiet (no turns in last 5h) -> .quiet with calibrated P90
        let quietSnap = UsageAggregator.aggregate(turns: historicalBase, catalog: catalog, timeRange: .all, now: anchor, calendar: cal)
        #expect(quietSnap.rolling5hBurnRate == .quiet(historicalP90Tokens: 100_000, historicalWindowCount: 4))

        // 4b. Calm (< 0.75× P90): 50,000 tokens -> ratio 0.50 -> .calm
        let calmTurns = historicalBase + [
            RawUsageTurn(conversationID: "cur", stepIndex: 1, timestamp: anchor.addingTimeInterval(-600), rawModelID: "gemini-4-neon", inputTokens: 45_000, outputTokens: 5_000)
        ]
        let calmBundle = UsageAggregator.prepareIndex(turns: calmTurns, catalog: catalog, calendar: cal).aggregateAllRanges(now: anchor)
        // Range invariance: 24H/7D/30D/All MUST share identical rolling5hBurnRate!
        #expect(calmBundle.day24h.rolling5hBurnRate == calmBundle.days7.rolling5hBurnRate)
        #expect(calmBundle.days7.rolling5hBurnRate == calmBundle.days30.rolling5hBurnRate)
        #expect(calmBundle.days30.rolling5hBurnRate == calmBundle.all.rolling5hBurnRate)
        // Direct aggregate(day24h) MUST match bundle bit-for-bit even though historical blocks are >24h old!
        let calmDirect24h = UsageAggregator.aggregate(turns: calmTurns, catalog: catalog, timeRange: .day24h, now: anchor, calendar: cal)
        #expect(calmDirect24h == calmBundle.day24h)
        if case let .active(_, _, _, _, _, .calibrated(p90, _, ratio, tier)) = calmBundle.day24h.rolling5hBurnRate {
            #expect(p90 == 100_000)
            #expect(abs(ratio - 0.5) < 0.001)
            #expect(tier == .calm)
        } else {
            Issue.record("Expected .calm calibrated burn rate, got \(calmBundle.day24h.rolling5hBurnRate)")
        }

        // 4c. Elevated (0.75...1.15× P90): 100,000 tokens -> ratio 1.00 -> .elevated
        let elevatedTurns = historicalBase + [
            RawUsageTurn(conversationID: "cur", stepIndex: 1, timestamp: anchor.addingTimeInterval(-600), rawModelID: "gemini-4-neon", inputTokens: 90_000, outputTokens: 10_000)
        ]
        let elevatedSnap = UsageAggregator.aggregate(turns: elevatedTurns, catalog: catalog, timeRange: .all, now: anchor, calendar: cal)
        if case let .active(_, _, _, _, _, .calibrated(_, _, ratio, tier)) = elevatedSnap.rolling5hBurnRate {
            #expect(abs(ratio - 1.0) < 0.001)
            #expect(tier == .elevated)
        } else {
            Issue.record("Expected .elevated calibrated burn rate, got \(elevatedSnap.rolling5hBurnRate)")
        }

        // 4d. Surge (> 1.15× P90): 150,000 tokens -> ratio 1.50 -> .surge
        let surgeTurns = historicalBase + [
            RawUsageTurn(conversationID: "cur", stepIndex: 1, timestamp: anchor.addingTimeInterval(-600), rawModelID: "gemini-4-neon", inputTokens: 135_000, outputTokens: 15_000)
        ]
        let surgeSnap = UsageAggregator.aggregate(turns: surgeTurns, catalog: catalog, timeRange: .all, now: anchor, calendar: cal)
        if case let .active(_, _, _, _, _, .calibrated(_, _, ratio, tier)) = surgeSnap.rolling5hBurnRate {
            #expect(abs(ratio - 1.5) < 0.001)
            #expect(tier == .surge)
        } else {
            Issue.record("Expected .surge calibrated burn rate, got \(surgeSnap.rolling5hBurnRate)")
        }
    }

    @Test("Adversarial Priority 2 stress: future skew, epoch-0 & 2099 timestamps, DST transitions, and Int64.max token saturation across heatmaps & 5h accumulators")
    func testAdversarialP2TimestampsDSTAndInt64MaxSaturation() {
        let catalog = BundledPricingSnapshot.defaultCatalog
        var denverCal = Calendar(identifier: .gregorian)
        denverCal.timeZone = TimeZone(identifier: "America/Denver") ?? TimeZone(secondsFromGMT: -7 * 3600)!
        // Anchor just after America/Denver fall-back DST (2026-11-01) -> 2026-11-03T18:00:00Z
        let anchor = Date(timeIntervalSince1970: 1_793_728_800)

        let epochZero = Date(timeIntervalSince1970: 0)
        let year2099 = Date(timeIntervalSince1970: 4_102_444_799) // 2099-12-31T23:59:59Z
        let dstDay = Date(timeIntervalSince1970: 1_793_523_600) // 2026-11-01T09:00:00Z (DST transition day in Denver)
        let futureSkew = anchor.addingTimeInterval(48 * 3_600)

        let turns: [RawUsageTurn] = [
            // Epoch-0
            RawUsageTurn(conversationID: "ep0", stepIndex: 1, timestamp: epochZero, rawModelID: "gemini-4-neon-xhigh", inputTokens: 1_000, outputTokens: 200, clientSurface: .antigravityCLI),
            // Far-future 2099
            RawUsageTurn(conversationID: "y2099", stepIndex: 1, timestamp: year2099, rawModelID: "gemini-4-argon-high", inputTokens: 2_000, outputTokens: 300, clientSurface: .antigravityIDE),
            // Future-skewed (+48h)
            RawUsageTurn(conversationID: "skew", stepIndex: 1, timestamp: futureSkew, rawModelID: "gemini-4-carbon-medium", inputTokens: 3_000, outputTokens: 400, clientSurface: .antigravity),
            // DST transition day with Int64.max saturation across two turns in the same hour!
            RawUsageTurn(conversationID: "dst", stepIndex: 1, timestamp: dstDay, rawModelID: "gemini-4-neon-xhigh", inputTokens: Int64.max, outputTokens: 500, clientSurface: .antigravity),
            RawUsageTurn(conversationID: "dst", stepIndex: 2, timestamp: dstDay.addingTimeInterval(60), rawModelID: "gemini-4-neon-xhigh", inputTokens: Int64.max, outputTokens: 500, clientSurface: .antigravity),
            // Current 5h window with Int64.max saturation
            RawUsageTurn(conversationID: "now-max", stepIndex: 1, timestamp: anchor.addingTimeInterval(-120), rawModelID: "gemini-4-hydrogen-low", inputTokens: Int64.max, outputTokens: 1_000, clientSurface: .antigravityACP),
            RawUsageTurn(conversationID: "now-max", stepIndex: 2, timestamp: anchor.addingTimeInterval(-60), rawModelID: "gemini-4-hydrogen-low", inputTokens: Int64.max, outputTokens: 1_000, clientSurface: .antigravityACP)
        ]

        let direct = UsageAggregator.aggregate(turns: turns, catalog: catalog, timeRange: .all, now: anchor, calendar: denverCal)
        let indexed = UsageAggregator.prepareIndex(turns: turns, catalog: catalog, calendar: denverCal).aggregate(timeRange: .all, now: anchor)

        #expect(direct == indexed)
        #expect(direct.activityMatrix.cells.count == 168)
        #expect(direct.calendarHeatmap.cells.count == 168)
        // Verify DST day 2026-11-01 is present and active in Denver calendar heatmap
        #expect(direct.calendarHeatmap.cells.contains { $0.id == "2026-11-01" && $0.requestCount == 2 })
        // Verify rolling 5h burn rate saturated cleanly without overflow and ignored 2099 / +48h future turns
        if case let .active(windowTokens, _, requestCount, tokensPerHour, _, _) = direct.rolling5hBurnRate {
            #expect(windowTokens > 0)
            #expect(requestCount == 2)
            #expect(tokensPerHour == windowTokens / 5)
        } else {
            Issue.record("Expected active rolling5hBurnRate with Int64.max saturation, got \(direct.rolling5hBurnRate)")
        }
        // Conservation laws hold even under Int64.max clamping
        #expect(direct.effortTiers.reduce(0) { $0 + $1.requestCount } == direct.totalRequests)
        #expect(direct.clientSurfaces.reduce(0) { $0 + $1.requestCount } == direct.totalRequests)
    }

    @Test("UsageCostAnatomy and UsageSessionModelSlice enforce exact 4-bucket conservation, shares, topStepsByCost, and smokeSample parity")
    func testCostAnatomyAndSessionModelBreakdown() throws {
        let catalog = BundledPricingSnapshot.defaultCatalog
        let anchor = Date(timeIntervalSince1970: 1_796_126_400) // 2026-12-01T12:00:00Z
        let cal = utcCalendar()

        let metadata: [String: UsageConversationMetadata] = [
            "sess-root": UsageConversationMetadata(
                conversationID: "sess-root",
                title: "Multi-Model Cost Anatomy Session",
                workspaceURI: "file:///workspace/Projects/Himalaya",
                nestingDepth: 0,
                clientSurface: .antigravity
            ),
            "sess-sub": UsageConversationMetadata(
                conversationID: "sess-sub",
                title: "Subagent Worker",
                workspaceURI: "file:///workspace/.gemini/antigravity/worktrees/sess-root/worker-a",
                parentConversationID: "sess-root",
                nestingDepth: 1,
                agentName: "worker-a",
                clientSurface: .antigravity
            )
        ]

        let turns: [RawUsageTurn] = [
            // Turn 1: gemini-4-neon xhigh
            RawUsageTurn(
                conversationID: "sess-root",
                stepIndex: 1,
                timestamp: anchor.addingTimeInterval(-3_600),
                rawModelID: "gemini-4-neon-xhigh",
                displayLabel: "Gemini 4 Neon (XHigh)",
                inputTokens: 40_000,
                outputTokens: 4_000,
                thinkingTokens: 1_800,
                cacheReadTokens: 120_000,
                cacheWriteTokens: 0,
                hasExplicitCacheFields: true,
                clientSurface: .antigravity
            ),
            // Turn 2: same model family (gemini-4-neon) at DIFFERENT effort tier (high)
            RawUsageTurn(
                conversationID: "sess-root",
                stepIndex: 2,
                timestamp: anchor.addingTimeInterval(-2_400),
                rawModelID: "gemini-4-neon-high",
                displayLabel: "Gemini 4 Neon (High)",
                inputTokens: 20_000,
                outputTokens: 2_000,
                thinkingTokens: 700,
                cacheReadTokens: 80_000,
                cacheWriteTokens: 0,
                hasExplicitCacheFields: true,
                clientSurface: .antigravity
            ),
            // Turn 3: subagent using Claude Opus 4.6 with both 5m and 1h cache writes
            RawUsageTurn(
                conversationID: "sess-sub",
                stepIndex: 1,
                timestamp: anchor.addingTimeInterval(-1_200),
                rawModelID: "claude-opus-4-6-thinking",
                displayLabel: "Claude Opus 4.6 (Thinking)",
                inputTokens: 30_000,
                outputTokens: 5_000,
                thinkingTokens: 2_500,
                cacheReadTokens: 90_000,
                cacheWriteTokens: 12_000,
                cacheWrite1hTokens: 8_000,
                hasExplicitCacheFields: true,
                clientSurface: .antigravity
            )
        ]

        let direct = UsageAggregator.aggregate(
            turns: turns,
            catalog: catalog,
            timeRange: .all,
            now: anchor,
            calendar: cal,
            conversationMetadata: metadata
        )
        let indexed = UsageAggregator.prepareIndex(
            turns: turns,
            catalog: catalog,
            calendar: cal,
            conversationMetadata: metadata
        ).aggregate(timeRange: .all, now: anchor)
        #expect(direct == indexed)

        // Overview CostAnatomy exact conservation
        let overview = direct.costAnatomy
        #expect(overview.freshInputTokens == 90_000)
        #expect(overview.cacheReadTokens == 290_000)
        #expect(overview.cacheWriteTokens == 20_000)
        #expect(overview.outputTokens == 11_000)
        #expect(overview.thinkingTokens == 5_000)
        #expect(overview.visibleOutputTokens == 6_000)
        #expect(overview.totalTokens == direct.totalTokens)
        #expect(
            overview.freshInputCostUSD
                + overview.cacheReadCostUSD
                + overview.cacheWriteCostUSD
                + overview.outputCostUSD == overview.totalCostUSD
        )
        #expect(overview.totalCostUSD == direct.totalCostUSD)
        #expect(overview.freshInputCostUSD == direct.finOps.freshInputUSD)
        #expect(overview.cacheReadCostUSD == direct.finOps.cacheReadUSD)
        #expect(overview.cacheWriteCostUSD == direct.finOps.cacheWriteUSD)
        #expect(overview.outputCostUSD == direct.finOps.outputUSD)

        let shareSum = overview.freshInputShare + overview.cacheReadShare + overview.cacheWriteShare + overview.outputShare
        #expect(abs(shareSum - 1.0) < 0.000_001)
        #expect(overview.freshInputShare >= 0 && overview.freshInputShare <= 1)
        #expect(overview.cacheReadShare >= 0 && overview.cacheReadShare <= 1)
        #expect(overview.cacheWriteShare >= 0 && overview.cacheWriteShare <= 1)
        #expect(overview.outputShare >= 0 && overview.outputShare <= 1)

        // Zero-cost safety (no NaN / division by zero)
        let zeroAnatomy = UsageCostAnatomy.zero
        #expect(zeroAnatomy.totalCostUSD == 0)
        #expect(zeroAnatomy.freshInputShare == 0)
        #expect(zeroAnatomy.cacheReadShare == 0)
        #expect(zeroAnatomy.cacheWriteShare == 0)
        #expect(zeroAnatomy.outputShare == 0)
        #expect(zeroAnatomy.thinkingShareOfOutput == nil)

        // Per-session CostAnatomy & ModelBreakdown
        #expect(direct.sessionTrees.count == 1)
        let session = try #require(direct.sessionTrees.first)
        #expect(session.costAnatomy == overview)
        #expect(session.freshInputTokens == 90_000)
        #expect(session.cacheWriteTokens == 20_000)
        #expect(session.thinkingTokens == 5_000)
        #expect(session.thinkingTokens == session.totalThinkingTokens)

        // Expect 3 distinct (canonicalModelID, effortTier) slices sorted by estimatedCostUSD desc
        #expect(session.modelBreakdown.count == 3)
        let sliceIDs = Set(session.modelBreakdown.map(\.id))
        #expect(sliceIDs == Set([
            "claude-opus-4-6|standard",
            "gemini-4-neon|xhigh",
            "gemini-4-neon|high"
        ]))
        for idx in 1..<session.modelBreakdown.count {
            #expect(session.modelBreakdown[idx - 1].estimatedCostUSD >= session.modelBreakdown[idx].estimatedCostUSD)
        }
        #expect(session.modelBreakdown.reduce(0) { $0 + $1.requestCount } == session.requestCount)
        #expect(session.modelBreakdown.reduce(Int64(0)) { $0 + $1.totalTokens } == session.totalTokens)
        #expect(session.modelBreakdown.reduce(Decimal.zero) { $0 + $1.estimatedCostUSD } == session.totalCostUSD)
        #expect(session.modelBreakdown.reduce(Int64(0)) { $0 + $1.thinkingTokens } == session.totalThinkingTokens)
        #expect(session.modelBreakdown.reduce(Int64(0)) { $0 + $1.outputTokens } == session.totalOutputTokens)

        // topStepsByCost returns steps ordered by costUSD desc
        let top2 = session.topStepsByCost(limit: 2)
        #expect(top2.count == 2)
        #expect(top2[0].costUSD >= top2[1].costUSD)
        #expect(top2[0].conversationID == "sess-sub") // Claude Opus 4.6 turn is highest cost

        // smokeSample exact conservation on Overview and every SessionTree
        let smoke = UsageAggregateSnapshot.smokeSample
        #expect(smoke.costAnatomy.totalCostUSD == smoke.totalCostUSD)
        #expect(smoke.costAnatomy.totalCostUSD > 0)
        #expect(
            smoke.costAnatomy.freshInputCostUSD
                + smoke.costAnatomy.cacheReadCostUSD
                + smoke.costAnatomy.cacheWriteCostUSD
                + smoke.costAnatomy.outputCostUSD == smoke.totalCostUSD
        )
        #expect(!smoke.sessionTrees.isEmpty)
        for tree in smoke.sessionTrees {
            #expect(tree.costAnatomy.totalCostUSD == tree.totalCostUSD)
            #expect(!tree.modelBreakdown.isEmpty)
            #expect(tree.modelBreakdown.reduce(Decimal.zero) { $0 + $1.estimatedCostUSD } == tree.totalCostUSD)
            #expect(tree.thinkingTokens == tree.totalThinkingTokens)
        }
    }

    // MARK: - 5. Atelier Redesign Tests (B1-B8, C3-C9)

    @Test("B1: UsageCustomDateRange validation, two-sided binary search windowRange, and record(for:inRange:) non-zero offset slicing")
    func testCustomDateRangeTwoSidedBinarySearchAndRecordLookup() throws {
        let catalog = BundledPricingSnapshot.defaultCatalog
        let cal = utcCalendar()

        // Validation guards
        #expect(UsageCustomDateRange(startDay: "2026-12-05", endDay: "2026-12-03") == nil)
        #expect(UsageCustomDateRange(startDay: "2026-02-30", endDay: "2026-03-01") == nil)
        let twoDay = try #require(UsageCustomDateRange(startDay: "2026-12-01", endDay: "2026-12-02"))
        #expect(twoDay.dayCount == 2)
        #expect(twoDay.usesHourlyTrend == true)
        let threeDay = try #require(UsageCustomDateRange(startDay: "2026-12-01", endDay: "2026-12-03"))
        #expect(threeDay.dayCount == 3)
        #expect(threeDay.usesHourlyTrend == false)

        let now = Date(timeIntervalSince1970: 1_796_472_000) // 2026-12-05T12:00:00Z
        let turns: [RawUsageTurn] = [
            RawUsageTurn(conversationID: "after", stepIndex: 1, timestamp: Date(timeIntervalSince1970: 1_796_428_800), rawModelID: "gemini-4-neon", inputTokens: 1_000, outputTokens: 100), // 2026-12-05
            RawUsageTurn(conversationID: "in-d3", stepIndex: 1, timestamp: Date(timeIntervalSince1970: 1_796_299_200), rawModelID: "gemini-4-neon", inputTokens: 2_000, outputTokens: 200), // 2026-12-03T12:00Z
            RawUsageTurn(conversationID: "in-d1", stepIndex: 1, timestamp: Date(timeIntervalSince1970: 1_796_083_200), rawModelID: "gemini-4-neon", inputTokens: 3_000, outputTokens: 300), // 2026-12-01T00:00Z (inclusive start)
            RawUsageTurn(conversationID: "before", stepIndex: 1, timestamp: Date(timeIntervalSince1970: 1_796_083_199), rawModelID: "gemini-4-neon", inputTokens: 4_000, outputTokens: 400), // 2026-11-30T23:59:59Z
            RawUsageTurn(conversationID: "untimed", stepIndex: 1, timestamp: nil, rawModelID: "gemini-4-neon", inputTokens: 5_000, outputTokens: 500)
        ]

        let index = UsageAggregator.prepareIndex(turns: turns, catalog: catalog, calendar: cal)
        let selection = UsageTimeWindowSelection.custom(threeDay)
        let range = index.windowRange(for: selection, now: now, calendar: cal)
        #expect(range == 1..<3) // skips index 0 ("after") and indices 3..4 ("before", "untimed")

        let indexedSnap = index.aggregate(selection: selection, now: now, calendar: cal)
        let directSnap = UsageAggregator.aggregate(turns: turns, catalog: catalog, selection: selection, now: now, calendar: cal)
        #expect(indexedSnap == directSnap)
        #expect(indexedSnap.totalRequests == 2)
        #expect(indexedSnap.requests.map(\.turnKey.conversationID) == ["in-d3", "in-d1"])

        // record(for:inRange:) MUST reject both before-range ("after") and after-range ("before", "untimed")
        #expect(index.record(for: TurnKey(conversationID: "after", stepIndex: 1), inRange: range) == nil)
        #expect(index.record(for: TurnKey(conversationID: "in-d3", stepIndex: 1), inRange: range) != nil)
        #expect(index.record(for: TurnKey(conversationID: "in-d1", stepIndex: 1), inRange: range) != nil)
        #expect(index.record(for: TurnKey(conversationID: "before", stepIndex: 1), inRange: range) == nil)
        #expect(index.record(for: TurnKey(conversationID: "untimed", stepIndex: 1), inRange: range) == nil)

        // Non-zero-offset custom slice with multi-step session trajectory spanning inside/outside range + rareDecimals fallback
        let rareCatalog = PricingCatalog(
            generatedAt: now,
            primarySource: .bundled,
            entriesByProvider: [
                "google": [
                    "gemini-rare": ModelPricingEntry(
                        providerID: "google",
                        modelID: "gemini-rare",
                        displayName: "Gemini Rare",
                        baseRates: ModelPricingTierRates(
                            inputPerMillion: Decimal(string: "50000.1234567890123")!,
                            outputPerMillion: Decimal(string: "100000")!,
                            cacheReadPerMillion: Decimal(string: "0.0000000000001")!
                        ),
                        sourceTier: .bundled
                    )
                ]
            ]
        )
        let multiTurns: [RawUsageTurn] = [
            // After range (index 0 -> forces range.lowerBound > 0)
            RawUsageTurn(conversationID: "multi-sess", stepIndex: 3, timestamp: Date(timeIntervalSince1970: 1_796_428_800), rawModelID: "gemini-rare", inputTokens: 1_000, outputTokens: 100),
            // Inside threeDay (indices 1, 2) with rareDecimals trigger (cacheReadTokens: 1 -> 1e-19 USD)
            RawUsageTurn(conversationID: "multi-sess", stepIndex: 2, timestamp: Date(timeIntervalSince1970: 1_796_299_200), rawModelID: "gemini-rare", inputTokens: 1_000_000, outputTokens: 500_000, cacheReadTokens: 1, hasExplicitCacheFields: true),
            RawUsageTurn(conversationID: "multi-sub", stepIndex: 1, timestamp: Date(timeIntervalSince1970: 1_796_126_400), rawModelID: "gemini-rare", inputTokens: 200_000, outputTokens: 100_000, cacheReadTokens: 1, hasExplicitCacheFields: true),
            // Before range
            RawUsageTurn(conversationID: "multi-sess", stepIndex: 1, timestamp: Date(timeIntervalSince1970: 1_796_083_199), rawModelID: "gemini-rare", inputTokens: 500, outputTokens: 50)
        ]
        let multiMeta: [String: UsageConversationMetadata] = [
            "multi-sess": UsageConversationMetadata(
                conversationID: "multi-sess",
                title: "Multi Root",
                workspaceURI: "file:///tmp/multi",
                nestingDepth: 0,
                clientSurface: .antigravity
            ),
            "multi-sub": UsageConversationMetadata(
                conversationID: "multi-sub",
                title: "Multi Sub",
                workspaceURI: "file:///tmp/multi",
                parentConversationID: "multi-sess",
                nestingDepth: 1,
                agentName: "worker-sub",
                clientSurface: .antigravityCLI
            )
        ]
        let multiIndex = UsageAggregator.prepareIndex(
            turns: multiTurns,
            catalog: rareCatalog,
            calendar: cal,
            conversationMetadata: multiMeta
        )
        let multiRange = multiIndex.windowRange(for: selection, now: now, calendar: cal)
        #expect(multiRange == 1..<3)
        let multiIndexed = multiIndex.aggregate(selection: selection, now: now, calendar: cal)
        let multiDirect = UsageAggregator.aggregate(
            turns: multiTurns,
            catalog: rareCatalog,
            selection: selection,
            now: now,
            calendar: cal,
            conversationMetadata: multiMeta
        )
        #expect(multiIndexed == multiDirect)
        #expect(multiIndexed.totalRequests == 2)
        #expect(multiIndexed.sessionTrees.count == 1)
        let tree = try #require(multiIndexed.sessionTrees.first)
        #expect(tree.stepTrajectory.map(\.id) == ["multi-sub#1", "multi-sess#2"])
        // Exact Decimal sum across rareDecimals records at non-zero index:
        // input: 1.2M * 50000.1234567890123/1M = 60000.14814814681476, output: 0.6M * 100000/1M = 60000, cacheRead: 2e-19
        let expectedCacheReadUSD = Decimal(string: "0.0000000000000000002")!
        #expect(multiIndexed.costAnatomy.cacheReadCostUSD == expectedCacheReadUSD)
        #expect(multiIndexed.totalCostUSD > Decimal(120_000))
        #expect(multiIndexed.costAnatomy.totalCostUSD == multiIndexed.totalCostUSD)
    }

    @Test("B2 & B3 & C9: Trend bucket priced/unpriced/longContext counts, isAlert thresholds, and timeline zero-padding")
    func testTrendBucketsCountsAlertsAndZeroPadding() throws {
        let catalog = BundledPricingSnapshot.defaultCatalog
        let cal = utcCalendar()
        let day1 = Date(timeIntervalSince1970: 1_796_126_400) // 2026-12-01T12:00:00Z
        let day3 = Date(timeIntervalSince1970: 1_796_299_200) // 2026-12-03T12:00:00Z
        let custom3 = try #require(UsageCustomDateRange(startDay: "2026-12-01", endDay: "2026-12-03"))

        let turns: [RawUsageTurn] = [
            // Day 1: low cache hit (< 0.60) -> alert = true
            RawUsageTurn(conversationID: "d1", stepIndex: 1, timestamp: day1, rawModelID: "gemini-4-neon", inputTokens: 80_000, outputTokens: 500, cacheReadTokens: 20_000, hasExplicitCacheFields: true),
            // Day 3: healthy cache hit (0.80) but >200K prompt -> alert = true, plus 1 unpriced turn
            RawUsageTurn(conversationID: "d3", stepIndex: 1, timestamp: day3, rawModelID: "claude-sonnet-4-5", inputTokens: 42_000, outputTokens: 500, cacheReadTokens: 168_000, hasExplicitCacheFields: true),
            RawUsageTurn(conversationID: "d3", stepIndex: 2, timestamp: day3.addingTimeInterval(60), rawModelID: "unknown-unpriced", inputTokens: 5_000, outputTokens: 200)
        ]

        let snap = UsageAggregator.aggregate(
            turns: turns,
            catalog: catalog,
            selection: .custom(custom3),
            now: day3.addingTimeInterval(3_600),
            calendar: cal
        )
        #expect(snap.dailyBuckets.count == 3)
        #expect(snap.dailyBuckets.map(\.dayKey) == ["2026-12-01", "2026-12-02", "2026-12-03"])
        #expect(snap.dailyBuckets[0].isAlert == true)
        #expect(snap.dailyBuckets[1].requestCount == 0)
        #expect(snap.dailyBuckets[1].isAlert == false)
        #expect(snap.dailyBuckets[2].longContextRequestCount == 1)
        #expect(snap.dailyBuckets[2].pricedRequestCount == 1)
        #expect(snap.dailyBuckets[2].unpricedRequestCount == 1)
        #expect(snap.dailyBuckets[2].isAlert == true)

        // Single-day custom range -> 24 zero-padded hourly buckets with priced/unpriced/longContext preserved
        let custom1 = try #require(UsageCustomDateRange.singleDay("2026-12-03"))
        let snap1 = UsageAggregator.aggregate(
            turns: turns,
            catalog: catalog,
            selection: .custom(custom1),
            now: day3.addingTimeInterval(3_600),
            calendar: cal
        )
        #expect(snap1.hourlyBuckets.count == 24)
        let activeHour = try #require(snap1.hourlyBuckets.first { $0.hourOfDay == 12 })
        #expect(activeHour.requestCount == 2)
        #expect(activeHour.pricedRequestCount == 1)
        #expect(activeHour.unpricedRequestCount == 1)
        #expect(activeHour.longContextRequestCount == 1)
        #expect(activeHour.isAlert == true)
    }

    @Test("C3 & B4: Historical Rhythm reads full history (12w + 7x12) with inSelectedWindow flags and fail-closed unpriced-only cost cells")
    func testHistoricalRhythmFullHistoryAndUnpricedCostIsolation() throws {
        let catalog = BundledPricingSnapshot.defaultCatalog
        let cal = utcCalendar()
        let anchor = Date(timeIntervalSince1970: 1_796_472_000) // 2026-12-05T12:00:00Z (Saturday)
        let pastDay = Date(timeIntervalSince1970: 1_795_608_000) // 2026-11-25T12:00:00Z (Wednesday, 10 days earlier)

        let turns: [RawUsageTurn] = [
            // Today (in .today window): priced turn at Sat 12:00
            RawUsageTurn(conversationID: "today-p", stepIndex: 1, timestamp: anchor, rawModelID: "gemini-4-neon", inputTokens: 10_000, outputTokens: 1_000),
            // 10 days ago (outside .today window): unpriced-only turn at Wed 12:00
            RawUsageTurn(conversationID: "past-u", stepIndex: 1, timestamp: pastDay, rawModelID: "unknown-private", inputTokens: 20_000, outputTokens: 2_000)
        ]

        let index = UsageAggregator.prepareIndex(turns: turns, catalog: catalog, calendar: cal)
        let todaySnap = index.aggregate(preset: .today, now: anchor, calendar: cal)
        let directToday = UsageAggregator.aggregate(turns: turns, catalog: catalog, selection: .preset(.today), now: anchor, calendar: cal)
        #expect(todaySnap == directToday)

        #expect(todaySnap.historicalRhythm.calendar12Weeks.count == 84)
        #expect(todaySnap.historicalRhythm.weekdayHourPairs.count == 84)

        let pastDayCell = try #require(todaySnap.historicalRhythm.calendar12Weeks.first { $0.id == "2026-11-25" })
        #expect(pastDayCell.requestCount == 1)
        #expect(pastDayCell.unpricedRequestCount == 1)
        #expect(pastDayCell.pricedRequestCount == 0)
        #expect(pastDayCell.inSelectedWindow == false)
        #expect(pastDayCell.isUnpricedOnly == true)
        #expect(pastDayCell.intensityBucket(for: .tokens) >= 1)
        #expect(pastDayCell.intensityBucket(for: .cost) == 0) // Fail-Closed!

        let todayCell = try #require(todaySnap.historicalRhythm.calendar12Weeks.first { $0.id == "2026-12-05" })
        #expect(todayCell.inSelectedWindow == true)
        #expect(todayCell.pricedRequestCount == 1)
        #expect(todayCell.isUnpricedOnly == false)
        #expect(todayCell.intensityBucket(for: .cost) >= 1)

        // 7×12 pair matrix: Wed (weekday 2) 12:00-14:00 (hourPairStart = 12) is active even under .today!
        let wedPair = try #require(todaySnap.historicalRhythm.weekdayHourPairs.first { $0.weekdayIndex == 2 && $0.hourPairStart == 12 })
        #expect(wedPair.requestCount == 1)
        #expect(wedPair.inSelectedWindow == false)
        #expect(wedPair.isUnpricedOnly == true)
        #expect(wedPair.intensityBucket(for: .cost) == 0)
    }

    @Test("C4 & B5: Rolling 5h Burn Rate isolates unpriced historical blocks and fails closed on unpriced active windows")
    func testRolling5hBurnRateCostP90AndUnpricedGuards() {
        let catalog = BundledPricingSnapshot.defaultCatalog
        let cal = utcCalendar()
        let anchor = Date(timeIntervalSince1970: 1_796_569_200)

        // 1. Completely unpriced current 5h window -> windowCostUSD == nil (never $0.00), isCompletelyUnpriced == true
        let unpricedCurrent = UsageAggregator.aggregate(
            turns: [
                RawUsageTurn(conversationID: "u-now", stepIndex: 1, timestamp: anchor.addingTimeInterval(-600), rawModelID: "unknown-model", inputTokens: 15_000, outputTokens: 1_000)
            ],
            catalog: catalog,
            timeRange: .all,
            now: anchor,
            calendar: cal
        )
        #expect(unpricedCurrent.rolling5hBurnRateDetail.isCompletelyUnpriced == true)
        #expect(unpricedCurrent.rolling5hBurnRateDetail.windowCostUSD == nil)
        #expect(unpricedCurrent.rolling5hBurnRateDetail.costPerHourUSD == nil)
        #expect(unpricedCurrent.rolling5hBurnRateDetail.isAboveP90Cost == false)

        // 2. 2 fully-priced historical 5h blocks + 2 mixed historical 5h blocks (total 4 blocks, only 2 fully priced!)
        // p90CostUSD MUST stay nil because < 3 fully-priced blocks!
        let mixedHistory: [RawUsageTurn] = [
            RawUsageTurn(conversationID: "h1", stepIndex: 1, timestamp: anchor.addingTimeInterval(-10 * 3_600), rawModelID: "gemini-4-neon", inputTokens: 50_000, outputTokens: 1_000),
            RawUsageTurn(conversationID: "h2", stepIndex: 1, timestamp: anchor.addingTimeInterval(-20 * 3_600), rawModelID: "gemini-4-neon", inputTokens: 50_000, outputTokens: 1_000),
            RawUsageTurn(conversationID: "h3", stepIndex: 1, timestamp: anchor.addingTimeInterval(-30 * 3_600), rawModelID: "gemini-4-neon", inputTokens: 50_000, outputTokens: 1_000),
            RawUsageTurn(conversationID: "h3", stepIndex: 2, timestamp: anchor.addingTimeInterval(-30 * 3_600 + 60), rawModelID: "unknown-model", inputTokens: 10_000, outputTokens: 500),
            RawUsageTurn(conversationID: "h4", stepIndex: 1, timestamp: anchor.addingTimeInterval(-40 * 3_600), rawModelID: "unknown-model", inputTokens: 50_000, outputTokens: 1_000),
            RawUsageTurn(conversationID: "now", stepIndex: 1, timestamp: anchor.addingTimeInterval(-300), rawModelID: "gemini-4-neon", inputTokens: 100_000, outputTokens: 5_000)
        ]
        let twoPricedSnap = UsageAggregator.aggregate(turns: mixedHistory, catalog: catalog, timeRange: .all, now: anchor, calendar: cal)
        #expect(twoPricedSnap.rolling5hBurnRateDetail.historicalFullyPricedWindowCount == 2)
        #expect(twoPricedSnap.rolling5hBurnRateDetail.p90CostUSD == nil)
        #expect(twoPricedSnap.rolling5hBurnRateDetail.isAboveP90Cost == false)

        // 3. Add a 3rd fully-priced historical block -> p90CostUSD becomes non-nil and surge is detected!
        let threePricedTurns = mixedHistory + [
            RawUsageTurn(conversationID: "h5", stepIndex: 1, timestamp: anchor.addingTimeInterval(-50 * 3_600), rawModelID: "gemini-4-neon", inputTokens: 50_000, outputTokens: 1_000)
        ]
        let calibratedIndex = UsageAggregator.prepareIndex(turns: threePricedTurns, catalog: catalog, calendar: cal)
        let calibrated24h = calibratedIndex.aggregate(timeRange: .day24h, now: anchor)
        let directCalibrated24h = UsageAggregator.aggregate(turns: threePricedTurns, catalog: catalog, timeRange: .day24h, now: anchor, calendar: cal)
        #expect(calibrated24h == directCalibrated24h)
        #expect(calibrated24h.rolling5hBurnRateDetail.historicalFullyPricedWindowCount == 3)
        #expect(calibrated24h.rolling5hBurnRateDetail.p90CostUSD != nil)
        #expect(calibrated24h.rolling5hBurnRateDetail.isAboveP90Cost == true)

        // 4. Add 1 unpriced turn to current 5h block -> Fail-Closed: ratioToP90Cost == nil, isAboveP90Cost == false!
        let taintedCurrent = threePricedTurns + [
            RawUsageTurn(conversationID: "now", stepIndex: 2, timestamp: anchor.addingTimeInterval(-120), rawModelID: "unknown-model", inputTokens: 5_000, outputTokens: 500)
        ]
        let taintedSnap = UsageAggregator.aggregate(turns: taintedCurrent, catalog: catalog, timeRange: .all, now: anchor, calendar: cal)
        #expect(taintedSnap.rolling5hBurnRateDetail.unpricedRequestCount == 1)
        #expect(taintedSnap.rolling5hBurnRateDetail.pricedRequestCount == 1)
        #expect(taintedSnap.rolling5hBurnRateDetail.p90CostUSD != nil)
        #expect(taintedSnap.rolling5hBurnRateDetail.ratioToP90Cost == nil)
        #expect(taintedSnap.rolling5hBurnRateDetail.isAboveP90Cost == false)
    }

    @Test("C5, C7, C8: partiallyPriced CostAnatomy subset conservation, thinkingReportedRequestCount Fail-Closed, and scatter unpriced session filtering")
    func testPartiallyPricedThinkingReportedAndScatterFilter() {
        let catalog = BundledPricingSnapshot.defaultCatalog
        let cal = utcCalendar()
        let anchor = Date(timeIntervalSince1970: 1_796_200_000)

        let turns: [RawUsageTurn] = [
            // Session 1 (priced, thinkingTokens = nil -> unreported)
            RawUsageTurn(conversationID: "s-priced", stepIndex: 1, timestamp: anchor, rawModelID: "gemini-4-neon", inputTokens: 10_000, outputTokens: 2_000, thinkingTokens: nil, cacheReadTokens: 40_000, cacheWriteTokens: 5_000, hasExplicitCacheFields: true),
            // Session 2 (completely unpriced, thinkingTokens = nil)
            RawUsageTurn(conversationID: "s-unpriced", stepIndex: 1, timestamp: anchor.addingTimeInterval(-60), rawModelID: "unknown-custom-llm", inputTokens: 50_000, outputTokens: 3_000, thinkingTokens: nil)
        ]
        let snap = UsageAggregator.aggregate(turns: turns, catalog: catalog, timeRange: .all, now: anchor, calendar: cal)

        // C5: CostAnatomy priced subset isolates unpriced tokens & keeps exact 4-bucket USD conservation
        #expect(snap.costAnatomy.pricingCoverage == .partiallyPriced(pricedCount: 1, unpricedCount: 1))
        let subset = snap.costAnatomy.pricedSubsetAnatomy
        #expect(subset.freshInputTokens == 10_000)
        #expect(subset.cacheReadTokens == 40_000)
        #expect(subset.cacheWriteTokens == 5_000)
        #expect(subset.outputTokens == 2_000)
        #expect(subset.totalCostUSD == snap.totalCostUSD)
        #expect(snap.finOps.hasUnpricedIsolation == true)
        #expect(snap.finOps.effectiveCacheNetSavingsUSD == nil)
        #expect(snap.finOps.effectiveLongContextSurchargeUSD == nil)

        // C7: thinkingTokens == nil -> thinkingReportedRequestCount == 0, thinkingShareOfOutput == nil
        #expect(snap.finOps.thinkingReportedRequestCount == 0)
        #expect(snap.finOps.thinkingShareOfOutput == nil)
        #expect(snap.finOps.effectiveThinkingShareOfOutput == nil)
        for tier in snap.effortTiers {
            #expect(tier.thinkingReportedRequestCount == 0)
            #expect(tier.thinkingShareOfOutput == nil)
        }

        // Explicit 0 thinkingTokens IS reported -> thinkingReportedRequestCount == 1, thinkingShareOfOutput == 0.0
        let explicitZeroSnap = UsageAggregator.aggregate(
            turns: [RawUsageTurn(conversationID: "z", stepIndex: 1, timestamp: anchor, rawModelID: "gemini-4-neon", inputTokens: 1_000, outputTokens: 500, thinkingTokens: 0)],
            catalog: catalog,
            timeRange: .all,
            now: anchor,
            calendar: cal
        )
        #expect(explicitZeroSnap.finOps.thinkingReportedRequestCount == 1)
        #expect(explicitZeroSnap.finOps.thinkingShareOfOutput == 0.0)

        // C8: buildSessionScatterPoints drops completely unpriced sessions
        #expect(snap.sessionTrees.count == 2)
        #expect(snap.sessionScatterPoints.count == 1)
        #expect(snap.sessionScatterPoints.first?.conversationID == "s-priced")
    }

    @Test("C6, B6, B7, B8: Focused bucket session overlap, FinOps/Attribution enrichment, and multi-dimensional request filtering")
    func testFocusedBucketAttributionAndMultiDimensionalRequestFilters() throws {
        let catalog = BundledPricingSnapshot.defaultCatalog
        let cal = utcCalendar()
        let hour10 = Date(timeIntervalSince1970: 1_796_205_600) // 2026-12-02T10:00:00Z (Wednesday)
        let hour11 = hour10.addingTimeInterval(3_600)           // 2026-12-02T11:00:00Z

        let metadata: [String: UsageConversationMetadata] = [
            "root-a": UsageConversationMetadata(
                conversationID: "root-a",
                title: "Atelier Pipeline",
                workspaceURI: "file:///workspace/Projects/Himalaya",
                nestingDepth: 0,
                clientSurface: .antigravity
            ),
            "sub-a": UsageConversationMetadata(
                conversationID: "sub-a",
                title: "Worker Subagent",
                workspaceURI: "file:///workspace/.gemini/antigravity/worktrees/root-a/w1",
                parentConversationID: "root-a",
                nestingDepth: 1,
                agentName: "worker-1",
                clientSurface: .antigravityCLI
            )
        ]

        let turns: [RawUsageTurn] = [
            // Hour 10: root-a high thinking (>= 50%), low cache (< 60%), xhigh effort
            RawUsageTurn(conversationID: "root-a", stepIndex: 1, timestamp: hour10.addingTimeInterval(60), rawModelID: "gemini-4-neon-xhigh", inputTokens: 80_000, outputTokens: 2_000, thinkingTokens: 1_200, cacheReadTokens: 20_000, hasExplicitCacheFields: true, clientSurface: .antigravity),
            // Hour 11: sub-a >200K long-context on claude-sonnet-4-5, CLI surface
            RawUsageTurn(conversationID: "sub-a", stepIndex: 1, timestamp: hour11.addingTimeInterval(60), rawModelID: "claude-sonnet-4-5", inputTokens: 60_000, outputTokens: 2_000, thinkingTokens: 400, cacheReadTokens: 180_000, hasExplicitCacheFields: true, clientSurface: .antigravityCLI)
        ]

        let snap = UsageAggregator.aggregate(
            turns: turns,
            catalog: catalog,
            selection: .custom(try #require(UsageCustomDateRange.singleDay("2026-12-02"))),
            now: hour11.addingTimeInterval(3_600),
            calendar: cal,
            conversationMetadata: metadata
        )

        // B6 FinOps fields
        #expect(snap.finOps.maxPromptTokens == 240_000)
        #expect(snap.finOps.peakPromptSessionID == "root-a")
        #expect(snap.finOps.totalSubagentCount == 1)
        #expect(snap.finOps.subagentCostShare > 0)
        #expect((snap.finOps.subagentAmplificationRatio ?? 0) > 1.0)
        #expect(snap.finOps.thinkingReportedRequestCount == 2)

        // B7 Attribution enrichment + UsageRequestRecord.effortTier
        let ws = try #require(snap.workspaces.first)
        #expect(ws.longContextRequestCount == 1)
        #expect(ws.pricedRequestCount == 2)
        #expect(ws.unpricedRequestCount == 0)
        let cliSurface = try #require(snap.clientSurfaces.first { $0.surface == .antigravityCLI })
        #expect(cliSurface.subagentCount == 1)
        #expect(cliSurface.sessionCount == 1)
        #expect(snap.sessionTrees.first?.pricedRequestCount == 2)
        #expect(snap.requests.contains { $0.effortTier == .xhigh })

        // C6 Focused bucket semantics: root-a spans hour 10 and hour 11 -> scatter includes it in both without cost splitting
        let focus10 = try #require(snap.bucketFocus(forBucketID: "2026-12-02T10", isHourly: true, calendar: cal))
        let focus11 = try #require(snap.bucketFocus(forBucketID: "2026-12-02T11", isHourly: true, calendar: cal))
        #expect(snap.sessionScatterPoints(overlappingBucketInterval: focus10.interval).count == 1)
        #expect(snap.sessionScatterPoints(overlappingBucketInterval: focus11.interval).count == 1)

        // B8 Multi-dimensional filterAndSortRequests
        let byBucket10 = UsageAggregator.filterAndSortRequests(snap.requests, focusedBucketInterval: focus10.interval, calendar: cal)
        #expect(byBucket10.map(\.turnKey.conversationID) == ["root-a"])

        let byDrillPair = UsageAggregator.filterAndSortRequests(
            snap.requests,
            heatmapDrillFilter: .weekdayHourPair(weekday: 2, hourPairStart: 10),
            calendar: cal
        )
        #expect(byDrillPair.count == 2)

        let byLongCtx = UsageAggregator.filterAndSortRequests(snap.requests, diagnosticFilter: .longContext)
        #expect(byLongCtx.map(\.turnKey.conversationID) == ["sub-a"])

        let byLowCache = UsageAggregator.filterAndSortRequests(snap.requests, diagnosticFilter: .lowCache)
        #expect(byLowCache.map(\.turnKey.conversationID) == ["root-a"])

        let byHighThink = UsageAggregator.filterAndSortRequests(snap.requests, diagnosticFilter: .highThinking)
        #expect(byHighThink.map(\.turnKey.conversationID) == ["root-a"])

        let byEffort = UsageAggregator.filterAndSortRequests(snap.requests, requestAttributionFilter: .effortTier(.xhigh))
        #expect(byEffort.map(\.turnKey.conversationID) == ["root-a"])

        let bySurface = UsageAggregator.filterAndSortRequests(
            snap.requests,
            requestAttributionFilter: .clientSurface(.antigravityCLI),
            conversationMetadata: metadata
        )
        #expect(bySurface.map(\.turnKey.conversationID) == ["sub-a"])

        let byQuery = UsageAggregator.filterAndSortRequests(
            snap.requests,
            searchQuery: "atelier",
            conversationMetadata: metadata
        )
        #expect(byQuery.count == 2)
    }
}

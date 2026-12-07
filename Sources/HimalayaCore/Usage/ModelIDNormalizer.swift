internal import Foundation

/// Result of 5-stage bounded fixed-point model ID normalization.
public struct NormalizedModelID: Sendable, Equatable, Hashable {
    /// Canonical family identifier used as the primary grouping key across Path A (SQLite)
    /// and Path B (JSONL) so effort tiers never split rows.
    public let canonicalFamilyID: String

    /// Explicit target provider when cross-namespace routing is required
    /// (e.g. `"google-vertex"` for `"openai/gpt-oss-120b-maas"`).
    public let explicitProviderID: String?

    /// Ordered first-party provider search priority for pricing lookup.
    /// Empty when `isDenylisted == true`.
    public let preferredProviders: [String]

    /// True when the input resolves to an ambiguous/generic denylisted token that
    /// MUST NEVER fuzzy match or be priced.
    public let isDenylisted: Bool

    /// Optional curated human-readable family display name (e.g. `"Gemini 4 Neon"`).
    public let canonicalDisplayName: String?

    public init(
        canonicalFamilyID: String,
        explicitProviderID: String?,
        preferredProviders: [String],
        isDenylisted: Bool,
        canonicalDisplayName: String?
    ) {
        self.canonicalFamilyID = canonicalFamilyID
        self.explicitProviderID = explicitProviderID
        self.preferredProviders = preferredProviders
        self.isDenylisted = isDenylisted
        self.canonicalDisplayName = canonicalDisplayName
    }
}

/// 5-stage bounded fixed-point normalizer for Antigravity, Anthropic, Google, and OpenAI model identifiers.
///
/// Pipeline stages:
/// 1. Cross-namespace explicit target routing & early denylist / localized picker resolution.
/// 2. Provider/regional prefix stripping, `@` annotation handling, and family-aware version dot normalization.
/// 3. Bounded fixed-point `while` loop (`maxIterations = 12`) stripping stacked effort, routing,
///    Bedrock version (`-v1:0`), and date (`-YYYYMMDD`, `-YYYY-MM-DD`) suffixes.
/// 4. Post-strip alias lookup (`MODEL_PLACEHOLDER_M*`, `gemini-pro-orchestrator*`, `gemini-flash-worker-agy`, etc.).
/// 5. Post-normalization hard denylist guard and first-party provider priority assignment.
public enum ModelIDNormalizer {
    /// Hard iteration bound guaranteeing O(1) termination even on adversarial suffix chains.
    public static let maxFixedPointIterations: Int = 12

    /// First-party providers accepted by the pricing engine.
    public static let allowedFirstPartyProviders: [String] = [
        "anthropic", "google", "google-vertex", "google-vertex-anthropic", "openai"
    ]

    /// Generic/routing tokens that MUST NEVER fuzzy-match or receive a price.
    public static let denylist: Set<String> = [
        "default", "gemini-default", "auto", "mini", "chat", "base",
        "claude", "anthropic", "gemini", "model", "router", "unknown",
        "none", "null", "openai", "gpt", "flash", "pro", "opus", "sonnet", "haiku"
    ]

    private static let regionalMarkupPrefixes: [String] = [
        "us-gov.", "apac.", "us.", "eu.", "jp.", "au.", "ca.", "in."
    ]

    private static let strippablePrefixes: [String] = [
        "google-vertex-anthropic/", "google-vertex/", "vertex_ai/", "vertex-ai/",
        "us-gov.", "global.", "apac.", "us.", "eu.", "jp.", "au.", "ca.", "in.",
        "anthropic/", "anthropic.", "bedrock/", "google/", "gemini/", "openai/"
    ]

    private static let subscriptionPrefixes: [String] = [
        "github_copilot/", "github-copilot/", "copilot/", "kimi-for-coding/",
        "opencode/", "cursor/", "windsurf/", "gmi/", "databricks/",
        "fireworks_ai/", "fireworks-ai/", "openrouter/", "together_ai/"
    ]

    /// Ordered longest-first so compound suffixes (e.g. `-extra-low`, `-safety-le`) strip cleanly.
    private static let strippableSuffixes: [String] = [
        "-cyber-permissive", "-customtools", "-extra-high", "-extra-low",
        "-safety-le", "-thinking", "-minimal", "-medium", "-tiered",
        "-latest", "-xhigh", "-high", "-low"
    ]

    private static let crossNamespaceTarget = (
        providerID: "google-vertex",
        modelKey: "openai/gpt-oss-120b-maas"
    )

    /// Cross-namespace explicit routes that MUST preserve their slash-delimited target key.
    private static let crossNamespaceRouteKeys: Set<String> = [
        "model_openai_gpt_oss_120b_medium", "model-openai-gpt-oss-120b-medium",
        "openai/gpt-oss-120b-maas", "google-vertex/openai/gpt-oss-120b-maas",
        "vertex_ai/openai/gpt-oss-120b-maas", "gpt-oss-120b-maas",
        "gpt-oss-120b-medium", "gpt-oss-120b", "gpt-oss 120b",
        "gpt-oss 120b (medium)", "gpt-oss 120b (中)"
    ]

    /// Localized picker / orchestrator display labels resolved before general stripping.
    private static let localizedDisplayAliases: [String: String] = expandGroupedMap([
        ("gemini-4-carbon", [
            "orchestrator", "orchestrator (carbon)", "orchestrator carbon",
            "编排模型", "编排器", "协调器", "编排模型 (carbon)", "编排器 (carbon)"
        ]),
        ("gemini-4-argon", [
            "orchestrator (argon)", "orchestrator argon", "编排模型 (argon)", "编排器 (argon)"
        ]),
        ("gemini-4-neon", [
            "orchestrator (neon)", "orchestrator neon", "编排模型 (neon)", "编排器 (neon)"
        ]),
        ("gemini-4-hydrogen", [
            "gemini 4 hydrogen (orchestrator)", "gemini flash (orchestrator worker)"
        ])
    ])

    /// Post-strip alias map covering Antigravity placeholders (`MODEL_PLACEHOLDER_M*`),
    /// orchestrator/worker aliases, and legacy Gemini responseModel identifiers.
    private static let postStripAliasMap: [String: String] = expandGroupedMap([
        ("claude-opus-4-6", ["model_placeholder_m26"]),
        ("claude-sonnet-4-6", ["model_placeholder_m35"]),
        ("claude-opus-5-5", ["model_placeholder_m400", "model_placeholder_m401", "model_placeholder_m402"]),
        ("claude-sonnet-5-5", ["model_placeholder_m403", "model_placeholder_m404", "model_placeholder_m405"]),
        ("gemini-4-neon", [
            "model_placeholder_m532", "model_placeholder_m533", "model_placeholder_m534",
            "model_placeholder_m535", "model_placeholder_m537", "gemini-pro-orchestrator-neon"
        ]),
        ("gemini-4-argon", [
            "model_placeholder_m417", "model_placeholder_m418", "model_placeholder_m419",
            "model_placeholder_m668", "model_placeholder_m681",
            "gemini-pro-orchestrator-argon", "gemini-pro-orchestrator-g1-pro"
        ]),
        ("gemini-4-carbon", [
            "model_placeholder_m427", "model_placeholder_m437", "model_placeholder_m438",
            "model_placeholder_m667", "gemini-pro-orchestrator", "gemini-pro-orchestrator-carbon"
        ]),
        ("gemini-4-hydrogen", [
            "model_placeholder_m525", "model_placeholder_m526", "model_placeholder_m527",
            "model_placeholder_m528", "model_placeholder_m530", "model_placeholder_m531",
            "model_placeholder_m578", "model_placeholder_m669",
            "gemini-flash-worker-agy", "gemini-4-hydrogen-sonar"
        ]),
        ("gemini-3.8-flash", [
            "model_placeholder_m318", "model_placeholder_m319", "model_placeholder_m320", "model_placeholder_m322"
        ]),
        ("gemini-3.7-flash", ["model_placeholder_m298", "model_placeholder_m299", "model_placeholder_m300"]),
        ("gemini-3.6-flash", [
            "model_placeholder_m71", "model_placeholder_m72", "model_placeholder_m73",
            "model_placeholder_m196", "model_placeholder_m264", "model_placeholder_m265", "model_placeholder_m266"
        ]),
        ("gemini-3.5-flash", [
            "model_placeholder_m20", "model_placeholder_m84", "model_placeholder_m132",
            "model_placeholder_m133", "model_placeholder_m187",
            "gemini-3-flash-a", "gemini-3-flash-b", "gemini-3-flash-agent"
        ]),
        ("gemini-3.1-pro-preview", [
            "model_placeholder_m16", "model_placeholder_m36", "model_placeholder_m37",
            "gemini-3.1-pro", "gemini-pro-default", "gemini-pro-agent"
        ]),
        ("gemini-3-flash-preview", ["model_placeholder_m18", "model_placeholder_m47", "gemini-3-flash"]),
        ("gemini-3.1-flash-image", ["model_placeholder_m21"])
    ])

    /// Curated human-readable family names for well-known canonical model IDs.
    private static let canonicalDisplayNames: [String: String] = [
        "gemini-4-neon": "Gemini 4 Neon", "gemini-4-argon": "Gemini 4 Argon",
        "gemini-4-carbon": "Gemini 4 Carbon", "gemini-4-hydrogen": "Gemini 4 Hydrogen",
        "gemini-3.8-flash": "Gemini 3.8 Flash", "gemini-3.7-flash": "Gemini 3.7 Flash",
        "gemini-3.6-flash": "Gemini 3.6 Flash", "gemini-3.5-flash": "Gemini 3.5 Flash",
        "gemini-3.5-flash-lite": "Gemini 3.5 Flash Lite", "gemini-3.1-pro-preview": "Gemini 3.1 Pro",
        "gemini-3.1-flash-lite": "Gemini 3.1 Flash Lite", "gemini-3.1-flash-image": "Gemini 3.1 Flash Image",
        "gemini-3-flash-preview": "Gemini 3 Flash", "claude-haiku-4-5": "Claude Haiku 4.5",
        "claude-sonnet-4-5": "Claude Sonnet 4.5", "claude-opus-4-6": "Claude Opus 4.6",
        "claude-sonnet-4-6": "Claude Sonnet 4.6", "claude-opus-5": "Claude Opus 5",
        "claude-sonnet-5": "Claude Sonnet 5", "claude-opus-5-5": "Claude Opus 5.5",
        "claude-sonnet-5-5": "Claude Sonnet 5.5", "openai/gpt-oss-120b-maas": "GPT-OSS 120B",
        "gpt-5": "GPT-5", "gpt-5-mini": "GPT-5 Mini"
    ]

    private static let parentheticalStripTokens: Set<String> = [
        "high", "medium", "low", "xhigh", "extra high", "extra-high", "extra low", "extra-low",
        "minimal", "thinking", "tiered", "tiered high", "tiered xhigh",
        "高", "中", "低", "超高", "极高", "思考", "强", "弱"
    ]

    private static let parentheticalEffortTags: [(tag: String, tier: UsageEffortTier)] = [
        ("(extra high)", .xhigh), ("(extra-high)", .xhigh), ("(xhigh)", .xhigh), ("(超高)", .xhigh), ("(极高)", .xhigh),
        ("(extra low)", .low), ("(extra-low)", .low), ("(minimal)", .low), ("(low)", .low), ("(极低)", .low), ("(低)", .low),
        ("(high)", .high), ("(高)", .high),
        ("(medium)", .medium), ("(med)", .medium), ("(中)", .medium)
    ]

    private static func expandGroupedMap(_ groups: [(target: String, keys: [String])]) -> [String: String] {
        var result: [String: String] = [:]
        for (target, keys) in groups { for key in keys { result[key] = target } }
        return result
    }

    /// Normalizes a raw model ID (or display label) through the 5-stage bounded fixed-point pipeline.
    public static func normalize(_ rawModelID: String) -> NormalizedModelID {
        let cleaned = rawModelID
            .replacingOccurrences(of: "（", with: "(")
            .replacingOccurrences(of: "）", with: ")")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return denylistedResult("unknown") }

        let lower = cleaned.lowercased()
        // Stage 1: Early denylist, cross-namespace explicit target routing, and localized picker aliases.
        if denylist.contains(lower) { return denylistedResult(lower) }
        if let routed = resolveSpecialRoute(lower) { return routed }

        // Stage 2: Parenthetical tier stripping, prefix normalization, `@` normalization, and version dots.
        var candidate = stripTrailingParentheticalTier(lower)
        if let routed = resolveSpecialRoute(candidate) { return routed }

        candidate = normalizeVersionDots(normalizeSeparators(normalizeAtAnnotations(stripProviderAndRegionalPrefixes(candidate))))
        if let routed = resolveCrossNamespace(candidate) { return routed }

        // Stage 3: Bounded fixed-point suffix stripping loop.
        candidate = stripSuffixesFixedPoint(candidate)

        // Stage 4: Post-strip alias lookup (stacked-suffix aliases & `MODEL_PLACEHOLDER_M*`).
        if let routed = resolveCrossNamespace(candidate) { return routed }
        if let mapped = postStripAliasMap[candidate] { candidate = mapped }

        // Stage 5: Hard denylist check & first-party provider priority assignment.
        guard !candidate.isEmpty, !denylist.contains(candidate) else {
            return denylistedResult(candidate.isEmpty ? "unknown" : candidate)
        }
        return buildResolvedResult(canonicalFamilyID: candidate, explicitProviderID: nil)
    }

    private static func resolveCrossNamespace(_ key: String) -> NormalizedModelID? {
        crossNamespaceRouteKeys.contains(key)
            ? buildResolvedResult(canonicalFamilyID: crossNamespaceTarget.modelKey, explicitProviderID: crossNamespaceTarget.providerID)
            : nil
    }

    /// Resolves a turn's raw model ID, falling back to `displayLabel` ONLY when `rawModelID`
    /// is denylisted/unknown (e.g. `gemini-default` or missing model field in early JSONL).
    public static func normalize(rawModelID: String, displayLabel: String?) -> NormalizedModelID {
        let primary = normalize(rawModelID)
        if !primary.isDenylisted {
            return primary
        }
        if let label = displayLabel?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty {
            let fallback = normalize(label)
            if !fallback.isDenylisted {
                return fallback
            }
        }
        return primary
    }

    /// Returns `true` for `$0` subscription, free-tier, or third-party reseller keys that must
    /// be rejected during remote pricing catalog ingestion.
    public static func isSubscriptionOrFreeKey(_ rawKey: String) -> Bool {
        let lower = rawKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.isEmpty { return true }
        if subscriptionPrefixes.contains(where: { lower.hasPrefix($0) }) { return true }
        return lower.hasSuffix(":free") || lower.hasSuffix("-free") || lower.hasSuffix("/free")
    }

    /// Returns `true` for regional markup keys (`us.*`, `eu.*`, `apac.*`, `jp.*`, `au.*`, `ca.*`, `in.*`, `us-gov.*`)
    /// which carry +10% / +20% regional surcharges in LiteLLM and must be rejected during catalog ingestion.
    public static func hasRegionalMarkupPrefix(_ rawKey: String) -> Bool {
        let lower = rawKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if regionalMarkupPrefixes.contains(where: { lower.hasPrefix($0) }) { return true }
        // Also catch regional prefixes nested right after a provider slash (e.g. `vertex_ai/us.anthropic.*`).
        return lower.split(separator: "/").contains { seg in
            regionalMarkupPrefixes.contains(where: { seg.hasPrefix($0) })
        }
    }

    /// Returns `true` if the provider ID is one of the 5 allowed first-party providers.
    public static func isAllowedFirstPartyProvider(_ providerID: String) -> Bool {
        allowedFirstPartyProviders.contains(providerID.lowercased())
    }

    /// Returns the ordered first-party provider lookup priority for a canonical model ID.
    public static func firstPartyProviderPriority(
        for canonicalFamilyID: String,
        explicitProviderID: String? = nil
    ) -> [String] {
        let id = canonicalFamilyID.lowercased()
        guard !id.isEmpty, !denylist.contains(id) else { return [] }

        var result: [String] = []
        if let explicit = explicitProviderID?.lowercased(), isAllowedFirstPartyProvider(explicit) {
            result.append(explicit)
        }

        let familyDefaults: [String]
        if id.hasPrefix("claude-") {
            familyDefaults = ["anthropic", "google-vertex-anthropic", "google-vertex"]
        } else if id.hasPrefix("gemini-") {
            familyDefaults = ["google", "google-vertex"]
        } else if id.hasPrefix("openai/") {
            familyDefaults = ["google-vertex", "openai"]
        } else if id.hasPrefix("gpt-") || id.hasPrefix("o1") || id.hasPrefix("o3") || id.hasPrefix("o4") || id.hasPrefix("chatgpt-") {
            familyDefaults = ["openai"]
        } else {
            familyDefaults = allowedFirstPartyProviders
        }

        for provider in familyDefaults where !result.contains(provider) {
            result.append(provider)
        }
        return result
    }

    /// Returns `true` for model families known to support context caching so Proto3 cold-start
    /// `cache_read == 0` turns are honestly counted in the `cacheHitRate` denominator.
    public static func supportsContextCaching(canonicalFamilyID: String) -> Bool {
        let id = canonicalFamilyID.lowercased()
        return id.hasPrefix("claude-")
            || id.hasPrefix("gemini-4") || id.hasPrefix("gemini-3") || id.hasPrefix("gemini-2.5")
            || id.hasPrefix("gpt-5") || id.hasPrefix("gpt-4")
            || id.hasPrefix("o1") || id.hasPrefix("o3") || id.hasPrefix("o4")
    }

    /// Returns a curated human-readable display name for a canonical family ID, or falls back to
    /// the canonical ID itself.
    public static func displayName(for canonicalFamilyID: String) -> String {
        canonicalDisplayNames[canonicalFamilyID] ?? canonicalFamilyID
    }

    // MARK: - Private Pipeline Helpers

    private static func resolveSpecialRoute(_ key: String) -> NormalizedModelID? {
        if crossNamespaceRouteKeys.contains(key) {
            return buildResolvedResult(
                canonicalFamilyID: crossNamespaceTarget.modelKey,
                explicitProviderID: crossNamespaceTarget.providerID
            )
        }
        if let localizedTarget = localizedDisplayAliases[key] {
            return buildResolvedResult(canonicalFamilyID: localizedTarget, explicitProviderID: nil)
        }
        return nil
    }

    private static func denylistedResult(_ id: String) -> NormalizedModelID {
        NormalizedModelID(
            canonicalFamilyID: id,
            explicitProviderID: nil,
            preferredProviders: [],
            isDenylisted: true,
            canonicalDisplayName: nil
        )
    }

    private static func buildResolvedResult(
        canonicalFamilyID: String,
        explicitProviderID: String?
    ) -> NormalizedModelID {
        NormalizedModelID(
            canonicalFamilyID: canonicalFamilyID,
            explicitProviderID: explicitProviderID,
            preferredProviders: firstPartyProviderPriority(for: canonicalFamilyID, explicitProviderID: explicitProviderID),
            isDenylisted: false,
            canonicalDisplayName: canonicalDisplayNames[canonicalFamilyID]
        )
    }

    private static func stripTrailingParentheticalTier(_ input: String) -> String {
        guard input.hasSuffix(")"), let openIndex = input.lastIndex(of: "(") else {
            return input
        }
        let inner = input[input.index(after: openIndex)..<input.index(before: input.endIndex)]
            .trimmingCharacters(in: .whitespaces)
        let prefix = input[..<openIndex].trimmingCharacters(in: .whitespaces)
        guard !prefix.isEmpty else { return input }

        let parts = inner.split(separator: "/").map { $0.trimmingCharacters(in: .whitespaces) }
        if !parts.isEmpty && parts.allSatisfy({ parentheticalStripTokens.contains($0) }) {
            return prefix
        }
        return input
    }

    private static func stripProviderAndRegionalPrefixes(_ input: String) -> String {
        var value = input
        for _ in 0..<4 {
            guard let prefix = strippablePrefixes.first(where: { value.hasPrefix($0) }) else { break }
            let remainder = String(value.dropFirst(prefix.count))
            guard !remainder.isEmpty else { break }
            value = remainder
        }
        return value
    }

    private static func normalizeAtAnnotations(_ input: String) -> String {
        guard let atIndex = input.lastIndex(of: "@") else { return input }
        let prefix = input[..<atIndex]
        let suffix = input[input.index(after: atIndex)...]
        guard !prefix.isEmpty else { return input }
        if suffix == "default" || suffix == "latest" {
            return String(prefix)
        }
        if isEightDigitYearDate(suffix.utf8) {
            return "\(prefix)-\(suffix)"
        }
        return input
    }

    private static func normalizeSeparators(_ input: String) -> String {
        var value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("model_placeholder_") {
            // Preserve exact underscore format for `model_placeholder_m*` lookup.
            return value
        }
        value = value.replacingOccurrences(of: " ", with: "-").replacingOccurrences(of: "_", with: "-")
        while value.contains("--") {
            value = value.replacingOccurrences(of: "--", with: "-")
        }
        while value.hasPrefix("-") { value.removeFirst() }
        while value.hasSuffix("-") { value.removeLast() }
        return value
    }

    private static func normalizeVersionDots(_ input: String) -> String {
        if input.hasPrefix("claude-") {
            // Claude canonical IDs use hyphens for major-minor versions (`claude-sonnet-4-6`, `claude-opus-5-5`).
            var chars = Array(input)
            for idx in 1..<(chars.count - 1) where chars[idx] == "." {
                if chars[idx - 1].isASCII && chars[idx - 1].isNumber
                    && chars[idx + 1].isASCII && chars[idx + 1].isNumber {
                    chars[idx] = "-"
                }
            }
            return String(chars)
        }

        if input.hasPrefix("gemini-") {
            // Gemini canonical IDs use dots for 3.x / 2.x minor versions (`gemini-3.8-flash`, `gemini-3.1-pro-preview`).
            let dottedPairs = [
                ("gemini-3-8-", "gemini-3.8-"), ("gemini-3-7-", "gemini-3.7-"),
                ("gemini-3-6-", "gemini-3.6-"), ("gemini-3-5-", "gemini-3.5-"),
                ("gemini-3-1-", "gemini-3.1-"), ("gemini-2-5-", "gemini-2.5-")
            ]
            for (hyphenated, dotted) in dottedPairs where input.hasPrefix(hyphenated) {
                return dotted + String(input.dropFirst(hyphenated.count))
            }
        }
        return input
    }

    private static func stripSuffixesFixedPoint(_ input: String) -> String {
        var candidate = input
        for _ in 0..<maxFixedPointIterations {
            let before = candidate
            if let stripped = stripBedrockVersionSuffix(candidate) ?? stripDateSuffix(candidate) {
                candidate = stripped
                continue
            }
            if let suffix = strippableSuffixes.first(where: { candidate.hasSuffix($0) && candidate.count > $0.count }) {
                candidate = String(candidate.dropLast(suffix.count))
                continue
            }
            if candidate == before { break }
        }
        return candidate
    }

    /// Strips Bedrock version suffixes like `-v1:0` or `-v2:1`.
    private static func stripBedrockVersionSuffix(_ input: String) -> String? {
        guard let colonIdx = input.lastIndex(of: ":") else { return nil }
        let afterColon = input[input.index(after: colonIdx)...]
        guard !afterColon.isEmpty, afterColon.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        let beforeColon = input[..<colonIdx]
        guard let vIdx = beforeColon.lastIndex(of: "v"), vIdx > beforeColon.startIndex else { return nil }
        let dashIdx = beforeColon.index(before: vIdx)
        guard beforeColon[dashIdx] == "-" else { return nil }
        let majorDigits = beforeColon[beforeColon.index(after: vIdx)...]
        guard !majorDigits.isEmpty, majorDigits.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        let remainder = String(beforeColon[..<dashIdx])
        return remainder.isEmpty ? nil : remainder
    }

    /// Strips `-YYYY-MM-DD` or `-YYYYMMDD` date suffixes.
    private static func stripDateSuffix(_ input: String) -> String? {
        let bytes = Array(input.utf8)
        let dash: UInt8 = 0x2D
        if bytes.count > 11 {
            let s = bytes.count - 11
            if bytes[s] == dash && bytes[s + 5] == dash && bytes[s + 8] == dash,
               isValidYMD(bytes[(s + 1)..<(s + 5)], bytes[(s + 6)..<(s + 8)], bytes[(s + 9)..<(s + 11)]) {
                return String(decoding: bytes[..<s], as: UTF8.self)
            }
        }
        if bytes.count > 9 {
            let s = bytes.count - 9
            if bytes[s] == dash, isEightDigitYearDate(bytes[(s + 1)...]) {
                return String(decoding: bytes[..<s], as: UTF8.self)
            }
        }
        return nil
    }

    private static func isEightDigitYearDate<C: Collection>(_ utf8: C) -> Bool where C.Element == UInt8 {
        guard utf8.count == 8 else { return false }
        let b = Array(utf8)
        return isValidYMD(b[0..<4], b[4..<6], b[6..<8])
    }

    private static func isValidYMD(_ yBytes: ArraySlice<UInt8>, _ mBytes: ArraySlice<UInt8>, _ dBytes: ArraySlice<UInt8>) -> Bool {
        guard let y = parseAsciiInt(yBytes), let m = parseAsciiInt(mBytes), let d = parseAsciiInt(dBytes) else { return false }
        return (2020...2099).contains(y) && (1...12).contains(m) && (1...31).contains(d)
    }

    private static func parseAsciiInt<C: Collection>(_ bytes: C) -> Int? where C.Element == UInt8 {
        var value = 0
        for byte in bytes {
            guard byte >= 0x30 && byte <= 0x39 else { return nil }
            value = value * 10 + Int(byte - 0x30)
        }
        return bytes.isEmpty ? nil : value
    }

    // MARK: - Effort Tier Extraction (Priority 2)

    /// Extracts an explicit effort tier from `rawModelID` (primary) or `displayLabel` (fallback).
    /// Never fabricates effort when absent — models without an effort suffix or picker tag map to `.standard`.
    public static func extractEffortTier(
        rawModelID: String,
        displayLabel: String? = nil
    ) -> UsageEffortTier {
        detectExplicitEffortTier(in: rawModelID)
            ?? displayLabel.flatMap(detectExplicitEffortTier)
            ?? .standard
    }

    private static func detectExplicitEffortTier(in input: String) -> UsageEffortTier? {
        let lowered = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lowered.isEmpty else { return nil }

        // 1. Parenthesized picker tags (checked longest-first so "(extra high)" beats "(high)")
        if let match = parentheticalEffortTags.first(where: { lowered.contains($0.tag) }) {
            return match.tier
        }

        // 2. Hyphen/underscore/whitespace-delimited tokens (checked compound/explicit-first)
        let normalized = lowered.replacingOccurrences(of: "_", with: "-").replacingOccurrences(of: " ", with: "-")
            .replacingOccurrences(of: "(", with: "-").replacingOccurrences(of: ")", with: "-")
        let tokens = normalized.split(separator: "-")
        guard !tokens.isEmpty else { return nil }

        if tokens.count >= 2 {
            for idx in 0..<(tokens.count - 1) where tokens[idx] == "extra" {
                if tokens[idx + 1] == "high" { return .xhigh }
                if tokens[idx + 1] == "low" { return .low }
            }
        }

        let tokenPasses: [[Substring: UsageEffortTier]] = [
            ["xhigh": .xhigh, "extrahigh": .xhigh, "minimal": .low, "extralow": .low],
            ["high": .high, "medium": .medium, "low": .low]
        ]
        for table in tokenPasses {
            for token in tokens { if let tier = table[token] { return tier } }
        }
        return nil
    }
}

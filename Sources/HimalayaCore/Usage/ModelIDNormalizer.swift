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
        "anthropic",
        "google",
        "google-vertex",
        "google-vertex-anthropic",
        "openai"
    ]

    /// Generic/routing tokens that MUST NEVER fuzzy-match or receive a price.
    public static let denylist: Set<String> = [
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
        "none",
        "null",
        "openai",
        "gpt",
        "flash",
        "pro",
        "opus",
        "sonnet",
        "haiku"
    ]

    private static let regionalMarkupPrefixes: [String] = [
        "us-gov.",
        "apac.",
        "us.",
        "eu.",
        "jp.",
        "au.",
        "ca.",
        "in."
    ]

    private static let strippablePrefixes: [String] = [
        "google-vertex-anthropic/",
        "google-vertex/",
        "vertex_ai/",
        "vertex-ai/",
        "us-gov.",
        "global.",
        "apac.",
        "us.",
        "eu.",
        "jp.",
        "au.",
        "ca.",
        "in.",
        "anthropic/",
        "anthropic.",
        "bedrock/",
        "google/",
        "gemini/",
        "openai/"
    ]

    private static let subscriptionPrefixes: [String] = [
        "github_copilot/",
        "github-copilot/",
        "copilot/",
        "kimi-for-coding/",
        "opencode/",
        "cursor/",
        "windsurf/",
        "gmi/",
        "databricks/",
        "fireworks_ai/",
        "fireworks-ai/",
        "openrouter/",
        "together_ai/"
    ]

    /// Ordered longest-first so compound suffixes (e.g. `-extra-low`, `-safety-le`) strip cleanly.
    private static let strippableSuffixes: [String] = [
        "-cyber-permissive",
        "-customtools",
        "-extra-high",
        "-extra-low",
        "-safety-le",
        "-thinking",
        "-minimal",
        "-medium",
        "-tiered",
        "-latest",
        "-xhigh",
        "-high",
        "-low"
    ]

    /// Cross-namespace explicit routes that MUST preserve their slash-delimited target key.
    private static let crossNamespaceRoutes: [String: (providerID: String, modelKey: String, displayName: String)] = [
        "model_openai_gpt_oss_120b_medium": ("google-vertex", "openai/gpt-oss-120b-maas", "GPT-OSS 120B"),
        "model-openai-gpt-oss-120b-medium": ("google-vertex", "openai/gpt-oss-120b-maas", "GPT-OSS 120B"),
        "openai/gpt-oss-120b-maas": ("google-vertex", "openai/gpt-oss-120b-maas", "GPT-OSS 120B"),
        "google-vertex/openai/gpt-oss-120b-maas": ("google-vertex", "openai/gpt-oss-120b-maas", "GPT-OSS 120B"),
        "vertex_ai/openai/gpt-oss-120b-maas": ("google-vertex", "openai/gpt-oss-120b-maas", "GPT-OSS 120B"),
        "gpt-oss-120b-maas": ("google-vertex", "openai/gpt-oss-120b-maas", "GPT-OSS 120B"),
        "gpt-oss-120b-medium": ("google-vertex", "openai/gpt-oss-120b-maas", "GPT-OSS 120B"),
        "gpt-oss-120b": ("google-vertex", "openai/gpt-oss-120b-maas", "GPT-OSS 120B"),
        "gpt-oss 120b": ("google-vertex", "openai/gpt-oss-120b-maas", "GPT-OSS 120B"),
        "gpt-oss 120b (medium)": ("google-vertex", "openai/gpt-oss-120b-maas", "GPT-OSS 120B"),
        "gpt-oss 120b (中)": ("google-vertex", "openai/gpt-oss-120b-maas", "GPT-OSS 120B")
    ]

    /// Localized picker / orchestrator display labels resolved before general stripping.
    private static let localizedDisplayAliases: [String: String] = [
        "orchestrator": "gemini-4-carbon",
        "orchestrator (carbon)": "gemini-4-carbon",
        "orchestrator carbon": "gemini-4-carbon",
        "编排模型": "gemini-4-carbon",
        "编排器": "gemini-4-carbon",
        "协调器": "gemini-4-carbon",
        "编排模型 (carbon)": "gemini-4-carbon",
        "编排器 (carbon)": "gemini-4-carbon",
        "orchestrator (argon)": "gemini-4-argon",
        "orchestrator argon": "gemini-4-argon",
        "编排模型 (argon)": "gemini-4-argon",
        "编排器 (argon)": "gemini-4-argon",
        "orchestrator (neon)": "gemini-4-neon",
        "orchestrator neon": "gemini-4-neon",
        "编排模型 (neon)": "gemini-4-neon",
        "编排器 (neon)": "gemini-4-neon",
        "gemini 4 hydrogen (orchestrator)": "gemini-4-hydrogen",
        "gemini flash (orchestrator worker)": "gemini-4-hydrogen"
    ]

    /// Post-strip alias map covering Antigravity placeholders (`MODEL_PLACEHOLDER_M*`),
    /// orchestrator/worker aliases, and legacy Gemini responseModel identifiers.
    private static let postStripAliasMap: [String: String] = [
        // Claude placeholders
        "model_placeholder_m26": "claude-opus-4-6",
        "model_placeholder_m35": "claude-sonnet-4-6",
        "model_placeholder_m400": "claude-opus-5-5",
        "model_placeholder_m401": "claude-opus-5-5",
        "model_placeholder_m402": "claude-opus-5-5",
        "model_placeholder_m403": "claude-sonnet-5-5",
        "model_placeholder_m404": "claude-sonnet-5-5",
        "model_placeholder_m405": "claude-sonnet-5-5",

        // Gemini 4 Neon placeholders & orchestrator
        "model_placeholder_m532": "gemini-4-neon",
        "model_placeholder_m533": "gemini-4-neon",
        "model_placeholder_m534": "gemini-4-neon",
        "model_placeholder_m535": "gemini-4-neon",
        "model_placeholder_m537": "gemini-4-neon",
        "gemini-pro-orchestrator-neon": "gemini-4-neon",

        // Gemini 4 Argon placeholders & orchestrators
        "model_placeholder_m417": "gemini-4-argon",
        "model_placeholder_m418": "gemini-4-argon",
        "model_placeholder_m419": "gemini-4-argon",
        "model_placeholder_m668": "gemini-4-argon",
        "model_placeholder_m681": "gemini-4-argon",
        "gemini-pro-orchestrator-argon": "gemini-4-argon",
        "gemini-pro-orchestrator-g1-pro": "gemini-4-argon",

        // Gemini 4 Carbon placeholders & default orchestrator
        "model_placeholder_m427": "gemini-4-carbon",
        "model_placeholder_m437": "gemini-4-carbon",
        "model_placeholder_m438": "gemini-4-carbon",
        "model_placeholder_m667": "gemini-4-carbon",
        "gemini-pro-orchestrator": "gemini-4-carbon",
        "gemini-pro-orchestrator-carbon": "gemini-4-carbon",

        // Gemini 4 Hydrogen placeholders & worker
        "model_placeholder_m525": "gemini-4-hydrogen",
        "model_placeholder_m526": "gemini-4-hydrogen",
        "model_placeholder_m527": "gemini-4-hydrogen",
        "model_placeholder_m528": "gemini-4-hydrogen",
        "model_placeholder_m530": "gemini-4-hydrogen",
        "model_placeholder_m531": "gemini-4-hydrogen",
        "model_placeholder_m578": "gemini-4-hydrogen",
        "model_placeholder_m669": "gemini-4-hydrogen",
        "gemini-flash-worker-agy": "gemini-4-hydrogen",
        "gemini-4-hydrogen-sonar": "gemini-4-hydrogen",

        // Gemini 3.8 / 3.7 / 3.6 Flash placeholders
        "model_placeholder_m318": "gemini-3.8-flash",
        "model_placeholder_m319": "gemini-3.8-flash",
        "model_placeholder_m320": "gemini-3.8-flash",
        "model_placeholder_m322": "gemini-3.8-flash",
        "model_placeholder_m298": "gemini-3.7-flash",
        "model_placeholder_m299": "gemini-3.7-flash",
        "model_placeholder_m300": "gemini-3.7-flash",
        "model_placeholder_m71": "gemini-3.6-flash",
        "model_placeholder_m72": "gemini-3.6-flash",
        "model_placeholder_m73": "gemini-3.6-flash",
        "model_placeholder_m196": "gemini-3.6-flash",
        "model_placeholder_m264": "gemini-3.6-flash",
        "model_placeholder_m265": "gemini-3.6-flash",
        "model_placeholder_m266": "gemini-3.6-flash",

        // Gemini 3.5 Flash placeholders & legacy aliases
        "model_placeholder_m20": "gemini-3.5-flash",
        "model_placeholder_m84": "gemini-3.5-flash",
        "model_placeholder_m132": "gemini-3.5-flash",
        "model_placeholder_m133": "gemini-3.5-flash",
        "model_placeholder_m187": "gemini-3.5-flash",
        "gemini-3-flash-a": "gemini-3.5-flash",
        "gemini-3-flash-b": "gemini-3.5-flash",
        "gemini-3-flash-agent": "gemini-3.5-flash",

        // Gemini 3.1 Pro placeholders & aliases
        "model_placeholder_m16": "gemini-3.1-pro-preview",
        "model_placeholder_m36": "gemini-3.1-pro-preview",
        "model_placeholder_m37": "gemini-3.1-pro-preview",
        "gemini-3.1-pro": "gemini-3.1-pro-preview",
        "gemini-pro-default": "gemini-3.1-pro-preview",
        "gemini-pro-agent": "gemini-3.1-pro-preview",

        // Gemini 3 Flash placeholders & aliases
        "model_placeholder_m18": "gemini-3-flash-preview",
        "model_placeholder_m47": "gemini-3-flash-preview",
        "gemini-3-flash": "gemini-3-flash-preview",

        // Dedicated image placeholder
        "model_placeholder_m21": "gemini-3.1-flash-image"
    ]

    /// Curated human-readable family names for well-known canonical model IDs.
    private static let canonicalDisplayNames: [String: String] = [
        "gemini-4-neon": "Gemini 4 Neon",
        "gemini-4-argon": "Gemini 4 Argon",
        "gemini-4-carbon": "Gemini 4 Carbon",
        "gemini-4-hydrogen": "Gemini 4 Hydrogen",
        "gemini-3.8-flash": "Gemini 3.8 Flash",
        "gemini-3.7-flash": "Gemini 3.7 Flash",
        "gemini-3.6-flash": "Gemini 3.6 Flash",
        "gemini-3.5-flash": "Gemini 3.5 Flash",
        "gemini-3.5-flash-lite": "Gemini 3.5 Flash Lite",
        "gemini-3.1-pro-preview": "Gemini 3.1 Pro",
        "gemini-3.1-flash-lite": "Gemini 3.1 Flash Lite",
        "gemini-3.1-flash-image": "Gemini 3.1 Flash Image",
        "gemini-3-flash-preview": "Gemini 3 Flash",
        "claude-haiku-4-5": "Claude Haiku 4.5",
        "claude-sonnet-4-5": "Claude Sonnet 4.5",
        "claude-opus-4-6": "Claude Opus 4.6",
        "claude-sonnet-4-6": "Claude Sonnet 4.6",
        "claude-opus-5": "Claude Opus 5",
        "claude-sonnet-5": "Claude Sonnet 5",
        "claude-opus-5-5": "Claude Opus 5.5",
        "claude-sonnet-5-5": "Claude Sonnet 5.5",
        "openai/gpt-oss-120b-maas": "GPT-OSS 120B",
        "gpt-5": "GPT-5",
        "gpt-5-mini": "GPT-5 Mini"
    ]

    /// Normalizes a raw model ID (or display label) through the 5-stage bounded fixed-point pipeline.
    public static func normalize(_ rawModelID: String) -> NormalizedModelID {
        let cleaned = rawModelID
            .replacingOccurrences(of: "（", with: "(")
            .replacingOccurrences(of: "）", with: ")")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard !cleaned.isEmpty else {
            return denylistedResult("unknown")
        }

        let lower = cleaned.lowercased()

        // Stage 1: Early denylist, cross-namespace explicit target routing, and localized picker aliases.
        if denylist.contains(lower) {
            return denylistedResult(lower)
        }

        if let route = crossNamespaceRoutes[lower] {
            return NormalizedModelID(
                canonicalFamilyID: route.modelKey,
                explicitProviderID: route.providerID,
                preferredProviders: firstPartyProviderPriority(
                    for: route.modelKey,
                    explicitProviderID: route.providerID
                ),
                isDenylisted: false,
                canonicalDisplayName: route.displayName
            )
        }

        if let localizedTarget = localizedDisplayAliases[lower] {
            return buildResolvedResult(canonicalFamilyID: localizedTarget, explicitProviderID: nil)
        }

        // Stage 2: Parenthetical tier stripping, prefix normalization, `@` normalization, and version dots.
        var candidate = stripTrailingParentheticalTier(lower)
        if let localizedAfterParen = localizedDisplayAliases[candidate] {
            return buildResolvedResult(canonicalFamilyID: localizedAfterParen, explicitProviderID: nil)
        }

        // Re-check cross-namespace after parenthetical stripping (e.g. "GPT-OSS 120B (High)").
        if let route = crossNamespaceRoutes[candidate] {
            return NormalizedModelID(
                canonicalFamilyID: route.modelKey,
                explicitProviderID: route.providerID,
                preferredProviders: firstPartyProviderPriority(
                    for: route.modelKey,
                    explicitProviderID: route.providerID
                ),
                isDenylisted: false,
                canonicalDisplayName: route.displayName
            )
        }

        candidate = stripProviderAndRegionalPrefixes(candidate)
        candidate = normalizeAtAnnotations(candidate)
        candidate = normalizeSeparators(candidate)
        candidate = normalizeVersionDots(candidate)

        // Check cross-namespace again after separator/prefix cleanup (e.g. "vertex_ai/gpt-oss-120b-medium").
        if let route = crossNamespaceRoutes[candidate] {
            return NormalizedModelID(
                canonicalFamilyID: route.modelKey,
                explicitProviderID: route.providerID,
                preferredProviders: firstPartyProviderPriority(
                    for: route.modelKey,
                    explicitProviderID: route.providerID
                ),
                isDenylisted: false,
                canonicalDisplayName: route.displayName
            )
        }

        // Stage 3: Bounded fixed-point suffix stripping loop.
        candidate = stripSuffixesFixedPoint(candidate)

        // Stage 4: Post-strip alias lookup (handles stacked-suffix aliases like
        // `gemini-pro-orchestrator-argon-high` -> `gemini-pro-orchestrator-argon` -> `gemini-4-argon`
        // and `MODEL_PLACEHOLDER_M*`).
        if let route = crossNamespaceRoutes[candidate] {
            return NormalizedModelID(
                canonicalFamilyID: route.modelKey,
                explicitProviderID: route.providerID,
                preferredProviders: firstPartyProviderPriority(
                    for: route.modelKey,
                    explicitProviderID: route.providerID
                ),
                isDenylisted: false,
                canonicalDisplayName: route.displayName
            )
        }

        if let mapped = postStripAliasMap[candidate] {
            candidate = mapped
        }

        // Stage 5: Hard denylist check & first-party provider priority assignment.
        if candidate.isEmpty || denylist.contains(candidate) {
            return denylistedResult(candidate.isEmpty ? "unknown" : candidate)
        }

        return buildResolvedResult(canonicalFamilyID: candidate, explicitProviderID: nil)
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
        for prefix in subscriptionPrefixes where lower.hasPrefix(prefix) {
            return true
        }
        if lower.hasSuffix(":free") || lower.hasSuffix("-free") || lower.hasSuffix("/free") {
            return true
        }
        return false
    }

    /// Returns `true` for regional markup keys (`us.*`, `eu.*`, `apac.*`, `jp.*`, `au.*`, `ca.*`, `in.*`, `us-gov.*`)
    /// which carry +10% / +20% regional surcharges in LiteLLM and must be rejected during catalog ingestion.
    public static func hasRegionalMarkupPrefix(_ rawKey: String) -> Bool {
        let lower = rawKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        for prefix in regionalMarkupPrefixes where lower.hasPrefix(prefix) {
            return true
        }
        // Also catch regional prefixes nested right after a provider slash (e.g. `vertex_ai/us.anthropic.*`).
        for segment in lower.split(separator: "/") {
            for prefix in regionalMarkupPrefixes where segment.hasPrefix(prefix) {
                return true
            }
        }
        return false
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
        if id.isEmpty || denylist.contains(id) {
            return []
        }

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
        if id.hasPrefix("claude-") {
            return true
        }
        if id.hasPrefix("gemini-4") || id.hasPrefix("gemini-3") || id.hasPrefix("gemini-2.5") {
            return true
        }
        if id.hasPrefix("gpt-5") || id.hasPrefix("gpt-4") || id.hasPrefix("o1") || id.hasPrefix("o3") || id.hasPrefix("o4") {
            return true
        }
        return false
    }

    /// Returns a curated human-readable display name for a canonical family ID, or falls back to
    /// the canonical ID itself.
    public static func displayName(for canonicalFamilyID: String) -> String {
        if let curated = canonicalDisplayNames[canonicalFamilyID] {
            return curated
        }
        return canonicalFamilyID
    }

    // MARK: - Private Pipeline Helpers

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
            preferredProviders: firstPartyProviderPriority(
                for: canonicalFamilyID,
                explicitProviderID: explicitProviderID
            ),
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
        guard !prefix.isEmpty else {
            return input
        }

        let tierTokens: Set<String> = [
            "high", "medium", "low", "xhigh", "extra high", "extra-high", "extra low", "extra-low",
            "minimal", "thinking", "tiered", "tiered high", "tiered xhigh",
            "高", "中", "低", "超高", "极高", "思考", "强", "弱"
        ]
        let parts = inner.split(separator: "/").map { $0.trimmingCharacters(in: .whitespaces) }
        if !parts.isEmpty && parts.allSatisfy({ tierTokens.contains($0) }) {
            return prefix
        }
        return input
    }

    private static func stripProviderAndRegionalPrefixes(_ input: String) -> String {
        var value = input
        for _ in 0..<4 {
            var matched = false
            for prefix in strippablePrefixes where value.hasPrefix(prefix) {
                let remainder = String(value.dropFirst(prefix.count))
                if !remainder.isEmpty {
                    value = remainder
                    matched = true
                    break
                }
            }
            if !matched {
                break
            }
        }
        return value
    }

    private static func normalizeAtAnnotations(_ input: String) -> String {
        guard let atIndex = input.lastIndex(of: "@") else {
            return input
        }
        let prefix = String(input[..<atIndex])
        let suffix = String(input[input.index(after: atIndex)...])
        guard !prefix.isEmpty else {
            return input
        }
        if suffix == "default" || suffix == "latest" {
            return prefix
        }
        if isEightDigitYearDate(suffix) {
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
        value = value.replacingOccurrences(of: " ", with: "-")
        value = value.replacingOccurrences(of: "_", with: "-")
        while value.contains("--") {
            value = value.replacingOccurrences(of: "--", with: "-")
        }
        while value.hasPrefix("-") {
            value.removeFirst()
        }
        while value.hasSuffix("-") {
            value.removeLast()
        }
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
                ("gemini-3-8-", "gemini-3.8-"),
                ("gemini-3-7-", "gemini-3.7-"),
                ("gemini-3-6-", "gemini-3.6-"),
                ("gemini-3-5-", "gemini-3.5-"),
                ("gemini-3-1-", "gemini-3.1-"),
                ("gemini-2-5-", "gemini-2.5-")
            ]
            for (hyphenated, dotted) in dottedPairs where input.hasPrefix(hyphenated) {
                return dotted + String(input.dropFirst(hyphenated.count))
            }
        }
        return input
    }

    private static func stripSuffixesFixedPoint(_ input: String) -> String {
        var candidate = input
        var iteration = 0

        while iteration < maxFixedPointIterations {
            iteration += 1
            let before = candidate

            if let stripped = stripBedrockVersionSuffix(candidate) {
                candidate = stripped
                continue
            }
            if let stripped = stripISODateSuffix(candidate) {
                candidate = stripped
                continue
            }
            if let stripped = stripCompactDateSuffix(candidate) {
                candidate = stripped
                continue
            }

            var strippedNamed = false
            for suffix in strippableSuffixes where candidate.hasSuffix(suffix) {
                let remainder = String(candidate.dropLast(suffix.count))
                if !remainder.isEmpty {
                    candidate = remainder
                    strippedNamed = true
                    break
                }
            }

            if !strippedNamed && candidate == before {
                break
            }
        }

        return candidate
    }

    /// Strips Bedrock version suffixes like `-v1:0` or `-v2:1`.
    private static func stripBedrockVersionSuffix(_ input: String) -> String? {
        guard let colonIdx = input.lastIndex(of: ":") else { return nil }
        let afterColon = input[input.index(after: colonIdx)...]
        guard !afterColon.isEmpty, afterColon.allSatisfy({ $0.isASCII && $0.isNumber }) else {
            return nil
        }
        let beforeColon = input[..<colonIdx]
        guard let vIdx = beforeColon.lastIndex(of: "v"),
              vIdx > beforeColon.startIndex else {
            return nil
        }
        let dashIdx = beforeColon.index(before: vIdx)
        guard beforeColon[dashIdx] == "-" else { return nil }
        let majorDigits = beforeColon[beforeColon.index(after: vIdx)...]
        guard !majorDigits.isEmpty, majorDigits.allSatisfy({ $0.isASCII && $0.isNumber }) else {
            return nil
        }
        let remainder = String(beforeColon[..<dashIdx])
        return remainder.isEmpty ? nil : remainder
    }

    /// Strips `-YYYY-MM-DD` date suffixes (e.g. `-2025-08-07`).
    private static func stripISODateSuffix(_ input: String) -> String? {
        let chars = Array(input)
        guard chars.count > 11 else { return nil }
        let start = chars.count - 11
        guard chars[start] == "-",
              chars[start + 5] == "-",
              chars[start + 8] == "-" else {
            return nil
        }
        let year = String(chars[(start + 1)..<(start + 5)])
        let month = String(chars[(start + 6)..<(start + 8)])
        let day = String(chars[(start + 9)..<(start + 11)])
        guard isValidYearMonthDay(year: year, month: month, day: day) else {
            return nil
        }
        let remainder = String(chars[..<start])
        return remainder.isEmpty ? nil : remainder
    }

    /// Strips `-YYYYMMDD` date suffixes (e.g. `-20250929`).
    private static func stripCompactDateSuffix(_ input: String) -> String? {
        let chars = Array(input)
        guard chars.count > 9 else { return nil }
        let start = chars.count - 9
        guard chars[start] == "-" else { return nil }
        let dateToken = String(chars[(start + 1)...])
        guard isEightDigitYearDate(dateToken) else { return nil }
        let remainder = String(chars[..<start])
        return remainder.isEmpty ? nil : remainder
    }

    private static func isEightDigitYearDate(_ token: String) -> Bool {
        let chars = Array(token)
        guard chars.count == 8, chars.allSatisfy({ $0.isASCII && $0.isNumber }) else {
            return false
        }
        let year = String(chars[0..<4])
        let month = String(chars[4..<6])
        let day = String(chars[6..<8])
        return isValidYearMonthDay(year: year, month: month, day: day)
    }

    private static func isValidYearMonthDay(year: String, month: String, day: String) -> Bool {
        guard let y = Int(year), (2020...2099).contains(y),
              let m = Int(month), (1...12).contains(m),
              let d = Int(day), (1...31).contains(d) else {
            return false
        }
        return true
    }

    // MARK: - Effort Tier Extraction (Priority 2)

    /// Extracts an explicit effort tier from `rawModelID` (primary) or `displayLabel` (fallback).
    /// Never fabricates effort when absent — models without an effort suffix or picker tag map to `.standard`.
    public static func extractEffortTier(
        rawModelID: String,
        displayLabel: String? = nil
    ) -> UsageEffortTier {
        if let fromRaw = detectExplicitEffortTier(in: rawModelID) {
            return fromRaw
        }
        if let label = displayLabel, let fromLabel = detectExplicitEffortTier(in: label) {
            return fromLabel
        }
        return .standard
    }

    private static func detectExplicitEffortTier(in input: String) -> UsageEffortTier? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lowered = trimmed.lowercased()

        // 1. Parenthesized picker tags (checked longest-first so "(extra high)" beats "(high)")
        if lowered.contains("(extra high)")
            || lowered.contains("(extra-high)")
            || lowered.contains("(xhigh)")
            || lowered.contains("(超高)")
            || lowered.contains("(极高)") {
            return .xhigh
        }
        if lowered.contains("(extra low)")
            || lowered.contains("(extra-low)")
            || lowered.contains("(minimal)")
            || lowered.contains("(low)")
            || lowered.contains("(极低)")
            || lowered.contains("(低)") {
            return .low
        }
        if lowered.contains("(high)") || lowered.contains("(高)") {
            return .high
        }
        if lowered.contains("(medium)") || lowered.contains("(med)") || lowered.contains("(中)") {
            return .medium
        }

        // 2. Hyphen/underscore/whitespace-delimited tokens (checked longest/compound-first)
        let normalized = lowered
            .replacingOccurrences(of: "_", with: "-")
            .replacingOccurrences(of: " ", with: "-")
            .replacingOccurrences(of: "(", with: "-")
            .replacingOccurrences(of: ")", with: "-")

        let tokens = normalized.split(separator: "-").map(String.init)
        guard !tokens.isEmpty else { return nil }

        // Check compound 2-token sequences first (`extra-high`, `extra-low`)
        if tokens.count >= 2 {
            for idx in 0..<(tokens.count - 1) {
                if tokens[idx] == "extra" && tokens[idx + 1] == "high" {
                    return .xhigh
                }
                if tokens[idx] == "extra" && tokens[idx + 1] == "low" {
                    return .low
                }
            }
        }

        // Check single explicit effort tokens
        for token in tokens {
            switch token {
            case "xhigh", "extrahigh":
                return .xhigh
            case "minimal", "extralow":
                return .low
            default:
                continue
            }
        }
        for token in tokens {
            switch token {
            case "high":
                return .high
            case "medium":
                return .medium
            case "low":
                return .low
            default:
                continue
            }
        }

        return nil
    }
}

import Foundation

// MARK: - Coding Agent Identity & Preferences

/// Supported local coding agent CLIs that can be bound to a running Himalaya Colab LLM endpoint.
public enum CodingAgentKind: String, CaseIterable, Codable, Sendable, Hashable, Identifiable {
    case pi
    case opencode
    case codex
    case claudeCode

    public var id: String { rawValue }

    /// Concise human-facing tool name (language-neutral proper noun).
    public var displayName: String {
        switch self {
        case .pi: return "Pi"
        case .opencode: return "OpenCode"
        case .codex: return "Codex"
        case .claudeCode: return "Claude Code"
        }
    }

    /// Executable name searched on PATH / standard Homebrew/local install directories.
    public var cliExecutableName: String {
        switch self {
        case .pi: return "pi"
        case .opencode: return "opencode"
        case .codex: return "codex"
        case .claudeCode: return "claude"
        }
    }

    /// Relative path under the user's home directory of the primary config file touched by Himalaya.
    public var relativeConfigPath: String {
        switch self {
        case .pi: return ".pi/agent/models.json"
        case .opencode: return ".config/opencode/opencode.json"
        case .codex: return ".codex/config.toml"
        case .claudeCode: return ".claude/settings.json"
        }
    }
}

/// Persisted user preferences for one-click coding agent import and automatic shutdown cleanup.
public struct CodingAgentBindingPreferences: Codable, Sendable, Equatable, Hashable {
    public var enabledAgents: Set<CodingAgentKind>
    /// Tracks whether the user has explicitly toggled agents so initial installed-agent preselection
    /// never overrides a user's deliberate empty selection on subsequent launches.
    public var hasCustomizedSelection: Bool
    public var autoImportOnReady: Bool
    public var autoCleanupOnStop: Bool

    public init(
        enabledAgents: Set<CodingAgentKind> = [],
        hasCustomizedSelection: Bool = false,
        autoImportOnReady: Bool = true,
        autoCleanupOnStop: Bool = true
    ) {
        self.enabledAgents = enabledAgents
        self.hasCustomizedSelection = hasCustomizedSelection
        self.autoImportOnReady = autoImportOnReady
        self.autoCleanupOnStop = autoCleanupOnStop
    }

    private enum CodingKeys: String, CodingKey {
        case enabledAgents
        case hasCustomizedSelection
        case autoImportOnReady
        case autoCleanupOnStop
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.enabledAgents = try container.decodeIfPresent(Set<CodingAgentKind>.self, forKey: .enabledAgents) ?? []
        self.hasCustomizedSelection = try container.decodeIfPresent(Bool.self, forKey: .hasCustomizedSelection) ?? !self.enabledAgents.isEmpty
        self.autoImportOnReady = try container.decodeIfPresent(Bool.self, forKey: .autoImportOnReady) ?? true
        self.autoCleanupOnStop = try container.decodeIfPresent(Bool.self, forKey: .autoCleanupOnStop) ?? true
    }
}

// MARK: - Coding Agent Binding State & Endpoint Descriptor

/// Explicit lifecycle phase for a single coding agent's Himalaya provider binding.
public enum CodingAgentBindingPhase: String, CaseIterable, Codable, Sendable, Equatable, Hashable {
    case notInstalled
    case readyToImport
    case imported
    case staleNeedsCleanup
    case modifiedByUser
    case failed
}

/// Complete, consistent endpoint and model descriptor shared between `llama-server` startup
/// and all local coding agent configuration writers.
public struct CodingAgentEndpointDescriptor: Sendable, Equatable, Hashable, Codable {
    public static let providerID = "himalaya-colab"
    public static let codexProviderID = "himalaya_colab"
    public static let codexProfileName = "himalaya"
    public static let localPlaceholderAPIKey = "himalaya-local"

    public let endpointID: String
    /// Root loopback URL WITHOUT `/v1` (e.g. `http://127.0.0.1:8000`) — required by Claude Code's `ANTHROPIC_BASE_URL`.
    public let baseURLRoot: String
    /// OpenAI-compatible base URL WITH `/v1` (e.g. `http://127.0.0.1:8000/v1`) — used by Pi, OpenCode, and Codex.
    public let openAIBaseURL: String
    /// Clean model alias passed to `llama-server --alias` and written into every coding agent config.
    public let modelAlias: String
    /// Human-readable display name shown in coding agent model pickers.
    public let modelDisplayName: String
    /// Context window length matched to `llama-server -c`.
    public let contextWindow: Int
    /// Maximum output tokens advertised to coding agent clients.
    public let maxTokens: Int
    /// Whether the model exposes reasoning / thinking traces.
    public let supportsReasoning: Bool

    public init(
        endpointID: String,
        baseURLRoot: String,
        openAIBaseURL: String,
        modelAlias: String,
        modelDisplayName: String,
        contextWindow: Int,
        maxTokens: Int,
        supportsReasoning: Bool
    ) {
        self.endpointID = endpointID
        self.baseURLRoot = Self.normalizedBaseURLRoot(baseURLRoot)
        self.openAIBaseURL = Self.normalizedOpenAIBaseURL(openAIBaseURL, fallbackRoot: self.baseURLRoot)
        self.modelAlias = Self.sanitizeModelAlias(modelAlias)
        self.modelDisplayName = modelDisplayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? self.modelAlias
            : modelDisplayName.trimmingCharacters(in: .whitespacesAndNewlines)
        self.contextWindow = max(4096, contextWindow)
        self.maxTokens = max(1024, min(maxTokens, self.contextWindow / 2))
        self.supportsReasoning = supportsReasoning
    }

    private enum CodingKeys: String, CodingKey {
        case endpointID
        case baseURLRoot
        case openAIBaseURL
        case modelAlias
        case modelDisplayName
        case contextWindow
        case maxTokens
        case supportsReasoning
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let endpointID = try container.decode(String.self, forKey: .endpointID)
        let baseURLRoot = try container.decode(String.self, forKey: .baseURLRoot)
        let openAIBaseURL = try container.decode(String.self, forKey: .openAIBaseURL)
        let modelAlias = try container.decode(String.self, forKey: .modelAlias)
        let modelDisplayName = try container.decode(String.self, forKey: .modelDisplayName)
        let contextWindow = try container.decode(Int.self, forKey: .contextWindow)
        let maxTokens = try container.decode(Int.self, forKey: .maxTokens)
        let supportsReasoning = try container.decode(Bool.self, forKey: .supportsReasoning)
        self.init(
            endpointID: endpointID,
            baseURLRoot: baseURLRoot,
            openAIBaseURL: openAIBaseURL,
            modelAlias: modelAlias,
            modelDisplayName: modelDisplayName,
            contextWindow: contextWindow,
            maxTokens: maxTokens,
            supportsReasoning: supportsReasoning
        )
    }

    /// Generates a deterministic, URL/TOML/CLI-safe clean model alias (e.g. `himalaya-qwen3-32b`).
    public static func makeModelAlias(modelID: String, customModelRepoID: String?) -> String {
        let rawBase: String
        if let custom = customModelRepoID?.trimmingCharacters(in: .whitespacesAndNewlines), !custom.isEmpty {
            let repoName = custom.split(separator: "/").last.map(String.init) ?? custom
            rawBase = stripGGUFSuffix(repoName)
        } else {
            rawBase = stripGGUFSuffix(modelID.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return sanitizeModelAlias(rawBase)
    }

    /// Generates a deterministic clean model alias directly from a `ComputeDraftConfig`.
    public static func makeModelAlias(for config: ComputeDraftConfig) -> String {
        makeModelAlias(modelID: config.modelID, customModelRepoID: config.customModelRepoID)
    }

    /// VRAM-adaptive `llama-server -c` context window:
    /// - `< 20 GB` (T4): `16384`
    /// - `20..<38 GB` (L4): `32768`
    /// - `>= 38 GB` (A100 40GB ECC ~39.59 GiB / A100 80GB / H100 / G4): `65536`
    public static func recommendedContextWindow(
        measuredVRAMGB: Double?,
        accelerator: ColabAccelerator
    ) -> Int {
        let effectiveVRAMGB: Double
        if let measured = measuredVRAMGB, measured.isFinite, measured > 0 {
            effectiveVRAMGB = measured
        } else {
            effectiveVRAMGB = accelerator.conservativeWorstCaseVRAMGB
        }
        if effectiveVRAMGB < 20.0 {
            return 16_384
        }
        if effectiveVRAMGB < 38.0 {
            return 32_768
        }
        return 65_536
    }

    /// Recommended max output tokens bounded by context window.
    public static func recommendedMaxTokens(contextWindow: Int) -> Int {
        min(8_192, max(2_048, contextWindow / 2))
    }

    /// Infers whether a model exposes reasoning / chain-of-thought traces from its active slug.
    /// Consistent with `makeModelAlias`: when `customModelRepoID` is non-empty, inspect ONLY `customModelRepoID`
    /// so a stale default `modelID` (e.g. `qwen3-32b`) never falsely marks non-reasoning custom models as reasoning.
    public static func detectsReasoningSupport(modelID: String, customModelRepoID: String?) -> Bool {
        let target: String
        if let custom = customModelRepoID?.trimmingCharacters(in: .whitespacesAndNewlines), !custom.isEmpty {
            target = custom.lowercased()
        } else {
            target = modelID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
        let reasoningMarkers = ["qwen3", "deepseek-r1", "qwq", "thinking", "reasoner", "-r1"]
        return reasoningMarkers.contains { target.contains($0) }
    }

    /// Builds a consistent descriptor for an active local loopback LLM tunnel.
    public static func make(
        endpointID: String,
        localPort: Int,
        config: ComputeDraftConfig,
        modelSpec: ComputeModelSpec?,
        measuredVRAMGB: Double?
    ) -> CodingAgentEndpointDescriptor {
        let root = "http://127.0.0.1:\(localPort)"
        let openAI = "\(root)/v1"
        let alias = makeModelAlias(for: config)
        let displayName = modelSpec?.displayName
            ?? config.customModelRepoID?.split(separator: "/").last.map(String.init)
            ?? config.modelID
        let contextWindow = recommendedContextWindow(
            measuredVRAMGB: measuredVRAMGB,
            accelerator: config.accelerator
        )
        let maxTokens = recommendedMaxTokens(contextWindow: contextWindow)
        let reasoning = detectsReasoningSupport(
            modelID: config.modelID,
            customModelRepoID: config.customModelRepoID
        )
        return CodingAgentEndpointDescriptor(
            endpointID: endpointID,
            baseURLRoot: root,
            openAIBaseURL: openAI,
            modelAlias: alias,
            modelDisplayName: displayName,
            contextWindow: contextWindow,
            maxTokens: maxTokens,
            supportsReasoning: reasoning
        )
    }

    private static func stripGGUFSuffix(_ raw: String) -> String {
        let lower = raw.lowercased()
        if lower.hasSuffix("-gguf") || lower.hasSuffix("_gguf") || lower.hasSuffix(".gguf") {
            return String(raw.dropLast(5))
        }
        return raw
    }

    private static func sanitizeModelAlias(_ raw: String) -> String {
        let lowered = raw.lowercased()
        var out = ""
        var prevDash = false
        for scalar in lowered.unicodeScalars {
            let isAlphaNum = (scalar >= "a" && scalar <= "z") || (scalar >= "0" && scalar <= "9")
            if isAlphaNum {
                out.append(Character(scalar))
                prevDash = false
            } else if !prevDash && !out.isEmpty {
                out.append("-")
                prevDash = true
            }
        }
        while out.hasSuffix("-") {
            out.removeLast()
        }
        guard !out.isEmpty else {
            return "himalaya-colab"
        }
        let prefixed = out.hasPrefix("himalaya-") ? out : "himalaya-\(out)"
        if prefixed.count <= 64 {
            return prefixed
        }
        var truncated = String(prefixed.prefix(64))
        while truncated.hasSuffix("-") {
            truncated.removeLast()
        }
        return truncated.isEmpty ? "himalaya-colab" : truncated
    }

    private static func normalizedBaseURLRoot(_ raw: String) -> String {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        if trimmed.lowercased().hasSuffix("/v1") {
            trimmed = String(trimmed.dropLast(3))
            while trimmed.hasSuffix("/") {
                trimmed.removeLast()
            }
        }
        return trimmed
    }

    private static func normalizedOpenAIBaseURL(_ raw: String, fallbackRoot: String) -> String {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        if trimmed.isEmpty {
            return "\(fallbackRoot)/v1"
        }
        if !trimmed.lowercased().hasSuffix("/v1") {
            return "\(trimmed)/v1"
        }
        return trimmed
    }
}

/// Snapshot of a single coding agent's installation and Himalaya binding state.
public struct CodingAgentBindingState: Sendable, Equatable, Hashable, Identifiable {
    public var id: CodingAgentKind { agent }
    public let agent: CodingAgentKind
    public let isInstalled: Bool
    public let executablePath: String?
    public let phase: CodingAgentBindingPhase
    public let activeEndpointID: String?
    public let modelAlias: String?
    public let detailMessage: String?

    public init(
        agent: CodingAgentKind,
        isInstalled: Bool,
        executablePath: String?,
        phase: CodingAgentBindingPhase,
        activeEndpointID: String? = nil,
        modelAlias: String? = nil,
        detailMessage: String? = nil
    ) {
        self.agent = agent
        self.isInstalled = isInstalled
        self.executablePath = executablePath
        self.phase = phase
        self.activeEndpointID = activeEndpointID
        self.modelAlias = modelAlias
        self.detailMessage = detailMessage
    }
}

// MARK: - Service Boundary Protocol (Independent of ComputeBackendService)

/// Isolated async service managing detection, idempotent import, and guaranteed cleanup
/// of Himalaya Colab provider bindings across supported local coding agent CLIs.
public protocol CodingAgentBindingManaging: Sendable {
    /// Probes PATH and standard installation directories for installed coding agent CLIs.
    func detectInstalledAgents() async -> [CodingAgentKind: String]

    /// Evaluates current per-agent installation & binding statuses against the persisted ledger
    /// and the currently active Colab endpoint (if any). Pass `nil` when idle to detect stale bindings.
    func currentStatuses(activeEndpointID: String?) async -> [CodingAgentKind: CodingAgentBindingState]

    /// Imports or updates Himalaya Colab provider configuration for the specified agents.
    func importBindings(
        agents: Set<CodingAgentKind>,
        descriptor: CodingAgentEndpointDescriptor
    ) async -> [CodingAgentKind: CodingAgentBindingState]

    /// Removes Himalaya Colab provider configuration for the specified agents, or all managed
    /// bindings when `agents` is `nil`.
    func cleanupBindings(agents: Set<CodingAgentKind>?) async -> [CodingAgentKind: CodingAgentBindingState]
}

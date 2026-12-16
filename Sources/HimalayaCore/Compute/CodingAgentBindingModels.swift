import Foundation

// MARK: - Coding Agent Identity & Preferences

/// Supported local coding agent CLIs that can be bound to a running Himalaya Colab LLM endpoint.
public enum CodingAgentKind: String, CaseIterable, Codable, Sendable, Hashable, Identifiable {
    case pi, opencode, codex, claudeCode

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .pi: "Pi"
        case .opencode: "OpenCode"
        case .codex: "Codex"
        case .claudeCode: "Claude Code"
        }
    }

    public var cliExecutableName: String {
        switch self {
        case .pi: "pi"
        case .opencode: "opencode"
        case .codex: "codex"
        case .claudeCode: "claude"
        }
    }
}

/// Persisted user preferences for one-click coding agent import and automatic shutdown cleanup.
public struct CodingAgentBindingPreferences: Codable, Sendable, Equatable, Hashable {
    public var enabledAgents: Set<CodingAgentKind>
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
        case enabledAgents, hasCustomizedSelection, autoImportOnReady, autoCleanupOnStop
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let agents = try c.decodeIfPresent(Set<CodingAgentKind>.self, forKey: .enabledAgents) ?? []
        self.init(
            enabledAgents: agents,
            hasCustomizedSelection: try c.decodeIfPresent(Bool.self, forKey: .hasCustomizedSelection) ?? !agents.isEmpty,
            autoImportOnReady: try c.decodeIfPresent(Bool.self, forKey: .autoImportOnReady) ?? true,
            autoCleanupOnStop: try c.decodeIfPresent(Bool.self, forKey: .autoCleanupOnStop) ?? true
        )
    }
}

// MARK: - Coding Agent Binding State & Endpoint Descriptor

/// Explicit lifecycle phase for a single coding agent's Himalaya provider binding.
public enum CodingAgentBindingPhase: String, CaseIterable, Codable, Sendable, Equatable, Hashable {
    case notInstalled, readyToImport, imported, staleNeedsCleanup, modifiedByUser, failed
}

/// Complete, consistent endpoint and model descriptor shared between `llama-server` startup
/// and all local coding agent configuration writers.
public struct CodingAgentEndpointDescriptor: Sendable, Equatable, Hashable, Codable {
    public static let providerID = "himalaya-colab"
    public static let codexProviderID = "himalaya_colab"
    public static let codexProfileName = "himalaya"
    public static let localPlaceholderAPIKey = "himalaya-local"

    public let endpointID: String
    public let baseURLRoot: String
    public let openAIBaseURL: String
    public let modelAlias: String
    public let modelDisplayName: String
    public let contextWindow: Int
    public let maxTokens: Int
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
        let trimmedName = modelDisplayName.trimmingCharacters(in: .whitespacesAndNewlines)
        self.modelDisplayName = trimmedName.isEmpty ? self.modelAlias : trimmedName
        self.contextWindow = max(4096, contextWindow)
        self.maxTokens = max(1024, min(maxTokens, self.contextWindow / 2))
        self.supportsReasoning = supportsReasoning
    }

    private enum CodingKeys: String, CodingKey {
        case endpointID, baseURLRoot, openAIBaseURL, modelAlias, modelDisplayName, contextWindow, maxTokens, supportsReasoning
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            endpointID: try c.decode(String.self, forKey: .endpointID),
            baseURLRoot: try c.decode(String.self, forKey: .baseURLRoot),
            openAIBaseURL: try c.decode(String.self, forKey: .openAIBaseURL),
            modelAlias: try c.decode(String.self, forKey: .modelAlias),
            modelDisplayName: try c.decode(String.self, forKey: .modelDisplayName),
            contextWindow: try c.decode(Int.self, forKey: .contextWindow),
            maxTokens: try c.decode(Int.self, forKey: .maxTokens),
            supportsReasoning: try c.decode(Bool.self, forKey: .supportsReasoning)
        )
    }

    public static func makeModelAlias(modelID: String, customModelRepoID: String?) -> String {
        let rawBase: String
        if let custom = customModelRepoID?.trimmingCharacters(in: .whitespacesAndNewlines), !custom.isEmpty {
            rawBase = stripGGUFSuffix(custom.split(separator: "/").last.map(String.init) ?? custom)
        } else {
            rawBase = stripGGUFSuffix(modelID.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return sanitizeModelAlias(rawBase)
    }

    public static func makeModelAlias(for config: ComputeDraftConfig) -> String {
        makeModelAlias(modelID: config.modelID, customModelRepoID: config.customModelRepoID)
    }

    public static func recommendedContextWindow(measuredVRAMGB: Double?, accelerator: ColabAccelerator) -> Int {
        let vram = (measuredVRAMGB.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }) ?? accelerator.conservativeWorstCaseVRAMGB
        if vram < 20.0 { return 16_384 }
        if vram < 38.0 { return 32_768 }
        return 65_536
    }

    public static func recommendedMaxTokens(contextWindow: Int) -> Int {
        let ctx = max(4_096, contextWindow)
        return min(32_768, max(2_048, ctx / 4))
    }

    public static func recommendedCodexAutoCompactTokenLimit(contextWindow: Int, maxTokens: Int) -> Int {
        let ctx = max(4_096, contextWindow)
        let reserve = max(maxTokens, ctx / 5)
        return max(2_048, ctx - reserve)
    }

    public static func detectsReasoningSupport(modelID: String, customModelRepoID: String?) -> Bool {
        let trimmedCustom = customModelRepoID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let target = (trimmedCustom?.isEmpty == false ? trimmedCustom! : modelID.trimmingCharacters(in: .whitespacesAndNewlines)).lowercased()
        if ["thinking", "reasoner"].contains(where: { target.contains($0) }) { return true }
        if ["qwen3-coder", "instruct-2507"].contains(where: { target.contains($0) }) { return false }
        return ["qwen3", "qwen4", "deepseek-r1", "qwq", "-r1", "_r1", "glm-4.5", "glm-4.6", "glm-4.7", "glm-z1", "gpt-oss", "magistral", "minimax-m1"].contains { target.contains($0) }
    }

    public static func resolvedContextWindow(
        actualContextWindow: Int?,
        config: ComputeDraftConfig,
        modelSpec: ComputeModelSpec?,
        measuredVRAMGB: Double?
    ) -> Int {
        if let actual = actualContextWindow, actual > 0 {
            return actual
        }
        if let override = config.extraLlamaContextOverride {
            if override > 0 { return override }
            if override == 0 {
                if let maxCtx = modelSpec?.maxContextTokens, maxCtx > 0 {
                    return maxCtx
                }
                return recommendedContextWindow(measuredVRAMGB: measuredVRAMGB, accelerator: config.accelerator)
            }
        }
        if let explicit = config.contextLength.tokenCount {
            if let maxCtx = modelSpec?.maxContextTokens, maxCtx > 0 {
                return min(explicit, maxCtx)
            }
            return explicit
        }
        return recommendedContextWindow(measuredVRAMGB: measuredVRAMGB, accelerator: config.accelerator)
    }

    public static func make(
        endpointID: String,
        localPort: Int,
        config: ComputeDraftConfig,
        modelSpec: ComputeModelSpec?,
        measuredVRAMGB: Double?,
        actualContextWindow: Int? = nil
    ) -> CodingAgentEndpointDescriptor {
        let root = "http://127.0.0.1:\(localPort)"
        let contextWindow = resolvedContextWindow(
            actualContextWindow: actualContextWindow,
            config: config,
            modelSpec: modelSpec,
            measuredVRAMGB: measuredVRAMGB
        )
        return CodingAgentEndpointDescriptor(
            endpointID: endpointID,
            baseURLRoot: root,
            openAIBaseURL: "\(root)/v1",
            modelAlias: makeModelAlias(for: config),
            modelDisplayName: modelSpec?.displayName
                ?? config.customModelRepoID?.split(separator: "/").last.map(String.init)
                ?? config.modelID,
            contextWindow: contextWindow,
            maxTokens: recommendedMaxTokens(contextWindow: contextWindow),
            supportsReasoning: detectsReasoningSupport(modelID: config.modelID, customModelRepoID: config.customModelRepoID)
        )
    }

    private static func stripGGUFSuffix(_ raw: String) -> String {
        let lower = raw.lowercased()
        return (lower.hasSuffix("-gguf") || lower.hasSuffix("_gguf") || lower.hasSuffix(".gguf")) ? String(raw.dropLast(5)) : raw
    }

    private static func sanitizeModelAlias(_ raw: String) -> String {
        var out = ""
        var prevDash = false
        for scalar in raw.lowercased().unicodeScalars {
            if (scalar >= "a" && scalar <= "z") || (scalar >= "0" && scalar <= "9") {
                out.append(Character(scalar))
                prevDash = false
            } else if !prevDash && !out.isEmpty {
                out.append("-")
                prevDash = true
            }
        }
        while out.hasSuffix("-") { out.removeLast() }
        guard !out.isEmpty else { return "himalaya-colab" }
        let prefixed = out.hasPrefix("himalaya-") ? out : "himalaya-\(out)"
        if prefixed.count <= 64 { return prefixed }
        var truncated = String(prefixed.prefix(64))
        while truncated.hasSuffix("-") { truncated.removeLast() }
        return truncated.isEmpty ? "himalaya-colab" : truncated
    }

    private static func normalizedBaseURLRoot(_ raw: String) -> String {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        if trimmed.lowercased().hasSuffix("/v1") {
            trimmed = String(trimmed.dropLast(3))
            while trimmed.hasSuffix("/") { trimmed.removeLast() }
        }
        return trimmed
    }

    private static func normalizedOpenAIBaseURL(_ raw: String, fallbackRoot: String) -> String {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        if trimmed.isEmpty { return "\(fallbackRoot)/v1" }
        return trimmed.lowercased().hasSuffix("/v1") ? trimmed : "\(trimmed)/v1"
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

public protocol CodingAgentBindingManaging: Sendable {
    func detectInstalledAgents() async -> [CodingAgentKind: String]
    func currentStatuses(activeEndpointID: String?) async -> [CodingAgentKind: CodingAgentBindingState]
    func importBindings(agents: Set<CodingAgentKind>, descriptor: CodingAgentEndpointDescriptor) async -> [CodingAgentKind: CodingAgentBindingState]
    func cleanupBindings(agents: Set<CodingAgentKind>?) async -> [CodingAgentKind: CodingAgentBindingState]
}

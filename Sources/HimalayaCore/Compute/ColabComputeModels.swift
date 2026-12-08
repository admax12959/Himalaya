public import Foundation

// MARK: - Compute Recipes & Accelerators

/// High-level workload recipe selected at the start of the V9 sentence composer.
public enum ComputeRecipe: String, Sendable, Equatable, Hashable, Codable, CaseIterable, Identifiable {
    case llm
    case comfyui
    case notebook

    public var id: String { rawValue }

    public var defaultAccelerator: ColabAccelerator {
        switch self {
        case .llm: return .a100
        case .comfyui: return .l4
        case .notebook: return .t4
        }
    }

    public var defaultRequire80GB: Bool {
        self == .llm
    }

    public var defaultModelID: String {
        switch self {
        case .llm: return "qwen3-32b"
        case .comfyui: return "flux-dev"
        case .notebook: return "nb-blank"
        }
    }

    public var defaultLocalPort: Int {
        switch self {
        case .llm: return 8000
        case .comfyui: return 8188
        case .notebook: return 8888
        }
    }

    public var defaultEndpointPath: String {
        switch self {
        case .llm: return "/v1"
        case .comfyui: return ""
        case .notebook: return "/lab"
        }
    }
}

/// Supported Google Colab GPU accelerators.
///
/// Key contract:
/// - `g4` and `h100` do NOT support `--high-mem` (`supportsHighMem == false`).
/// - `a100` may allocate either 40 GB or 80 GB unless strict 80 GB filtering is enabled,
///   so `conservativeWorstCaseVRAMGB` is `40.0` before `nvidia-smi` verification.
public enum ColabAccelerator: String, Sendable, Equatable, Hashable, Codable, CaseIterable, Identifiable {
    case t4
    case l4
    case a100
    case h100
    case g4

    public var id: String { rawValue }

    /// CLI flag value passed to `colab new --gpu <value>`.
    public var cliFlagValue: String {
        switch self {
        case .t4: return "T4"
        case .l4: return "L4"
        case .a100: return "A100"
        case .h100: return "H100"
        case .g4: return "G4"
        }
    }

    /// Advertised peak VRAM in GiB.
    public var nominalVRAMGB: Double {
        switch self {
        case .t4: return 16.0
        case .l4: return 24.0
        case .a100: return 80.0
        case .h100: return 80.0
        case .g4: return 96.0
        }
    }

    /// Conservative pre-allocation VRAM capacity in GiB when strict 80 GB enforcement is off.
    public var conservativeWorstCaseVRAMGB: Double {
        switch self {
        case .a100: return 40.0
        case .t4, .l4, .h100, .g4: return nominalVRAMGB
        }
    }

    /// Reference Colab compute unit burn rate (CU/hour).
    public var estimatedCUPerHour: Double {
        switch self {
        case .t4: return 1.9
        case .l4: return 4.8
        case .a100: return 11.8
        case .h100: return 18.5
        case .g4: return 9.6
        }
    }

    /// Whether `colab new` accepts `--high-mem` for this accelerator.
    /// G4 and H100 reject `--high-mem` on the Colab backend and must NEVER emit it.
    public var supportsHighMem: Bool {
        switch self {
        case .t4, .l4, .a100:
            return true
        case .h100, .g4:
            return false
        }
    }

    /// Whether this accelerator has mixed 40 GB / 80 GB pools requiring an optional strict 80 GB guard.
    public var supports80GBStrictFilter: Bool {
        self == .a100
    }

    /// Returns `true` only when `--high-mem` was requested AND the accelerator supports it.
    public func effectiveHighMemFlag(requested: Bool) -> Bool {
        requested && supportsHighMem
    }

    /// Attempts to parse a Colab hardware string (`T4`, `L4`, `A100`, `H100`, `G4`).
    public static func parseCLIHardware(_ raw: String) -> ColabAccelerator? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() {
        case "T4": return .t4
        case "L4": return .l4
        case "A100": return .a100
        case "H100": return .h100
        case "G4": return .g4
        default: return nil
        }
    }
}

/// Quantization preset for LLM inference (or automatic best-fit selection).
public enum QuantizationPreset: String, Sendable, Equatable, Hashable, Codable, CaseIterable, Identifiable {
    case auto
    case q8_0 = "Q8_0"
    case q6_K = "Q6_K"
    case q4_K_M = "Q4_K_M"

    public var id: String { rawValue }

    /// Concrete quantization levels ordered from highest fidelity to lowest memory footprint.
    public static let concretePresets: [QuantizationPreset] = [.q8_0, .q6_K, .q4_K_M]

    public var isConcrete: Bool {
        self != .auto
    }
}

// MARK: - Model Specs & Catalog

/// Declarative model metadata used for VRAM estimation and HF token gating.
/// Missing `weightsGBByQuant` or `kvCacheGB` intentionally triggers fail-closed `.unknown` VRAM degradation.
public struct ComputeModelSpec: Sendable, Equatable, Hashable, Codable, Identifiable {
    public let id: String
    public let recipe: ComputeRecipe
    public let displayName: String
    public let hfRepoID: String?
    public let requiresHFToken: Bool
    public let weightsGBByQuant: [QuantizationPreset: Double]?
    public let kvCacheGB: Double?

    public init(
        id: String,
        recipe: ComputeRecipe,
        displayName: String,
        hfRepoID: String? = nil,
        requiresHFToken: Bool = false,
        weightsGBByQuant: [QuantizationPreset: Double]?,
        kvCacheGB: Double?
    ) {
        self.id = id
        self.recipe = recipe
        self.displayName = displayName
        self.hfRepoID = hfRepoID
        self.requiresHFToken = requiresHFToken
        self.weightsGBByQuant = weightsGBByQuant
        self.kvCacheGB = kvCacheGB
    }

    public var hasCompleteVRAMMetadata: Bool {
        guard let weights = weightsGBByQuant, let kv = kvCacheGB, kv.isFinite, kv >= 0 else {
            return false
        }
        return QuantizationPreset.concretePresets.allSatisfy { preset in
            if let value = weights[preset] {
                return value.isFinite && value > 0
            }
            return false
        }
    }

    /// Returns `true` when `kvCacheGB` is finite and non-negative AND either the explicitly requested
    /// concrete quantization (or at least one concrete quantization when `.auto`) has finite positive weight.
    public func hasVRAMMetadata(for quantization: QuantizationPreset) -> Bool {
        guard let weights = weightsGBByQuant, let kv = kvCacheGB, kv.isFinite, kv >= 0 else {
            return false
        }
        if quantization.isConcrete {
            guard let value = weights[quantization] else { return false }
            return value.isFinite && value > 0
        }
        return QuantizationPreset.concretePresets.contains { preset in
            guard let value = weights[preset] else { return false }
            return value.isFinite && value > 0
        }
    }
}

/// Built-in curated models synchronized with the V9 prototype defaults.
public enum ComputeModelCatalog {
    public static let builtInModels: [ComputeModelSpec] = [
        ComputeModelSpec(
            id: "qwen3-32b",
            recipe: .llm,
            displayName: "Qwen3-32B",
            hfRepoID: "Qwen/Qwen3-32B-GGUF",
            requiresHFToken: false,
            weightsGBByQuant: [.q8_0: 36.0, .q6_K: 28.0, .q4_K_M: 21.0],
            kvCacheGB: 8.0
        ),
        ComputeModelSpec(
            id: "qwen25-14b",
            recipe: .llm,
            displayName: "Qwen2.5-14B",
            hfRepoID: "Qwen/Qwen2.5-14B-Instruct-GGUF",
            requiresHFToken: false,
            weightsGBByQuant: [.q8_0: 16.0, .q6_K: 13.0, .q4_K_M: 9.5],
            kvCacheGB: 4.0
        ),
        ComputeModelSpec(
            id: "qwen25-7b",
            recipe: .llm,
            displayName: "Qwen2.5-7B",
            hfRepoID: "Qwen/Qwen2.5-7B-Instruct-GGUF",
            requiresHFToken: false,
            weightsGBByQuant: [.q8_0: 9.0, .q6_K: 7.0, .q4_K_M: 5.5],
            kvCacheGB: 3.0
        ),
        ComputeModelSpec(
            id: "llama31-8b",
            recipe: .llm,
            displayName: "Llama 3.1 8B",
            hfRepoID: "meta-llama/Llama-3.1-8B-Instruct",
            requiresHFToken: true,
            weightsGBByQuant: [.q8_0: 9.0, .q6_K: 7.0, .q4_K_M: 5.5],
            kvCacheGB: 3.0
        ),
        ComputeModelSpec(
            id: "flux-dev",
            recipe: .comfyui,
            displayName: "FLUX.1-dev",
            hfRepoID: "black-forest-labs/FLUX.1-dev",
            requiresHFToken: true,
            weightsGBByQuant: [.q8_0: 12.5, .q6_K: 9.8, .q4_K_M: 7.0],
            kvCacheGB: 6.0
        ),
        ComputeModelSpec(
            id: "flux-schnell",
            recipe: .comfyui,
            displayName: "FLUX.1-schnell",
            hfRepoID: "black-forest-labs/FLUX.1-schnell",
            requiresHFToken: false,
            weightsGBByQuant: [.q8_0: 12.5, .q6_K: 9.8, .q4_K_M: 7.0],
            kvCacheGB: 5.5
        ),
        ComputeModelSpec(
            id: "sdxl",
            recipe: .comfyui,
            displayName: "SDXL 1.0",
            hfRepoID: "stabilityai/stable-diffusion-xl-base-1.0",
            requiresHFToken: false,
            weightsGBByQuant: [.q8_0: 7.0, .q6_K: 7.0, .q4_K_M: 7.0],
            kvCacheGB: 2.0
        ),
        ComputeModelSpec(
            id: "nb-blank",
            recipe: .notebook,
            displayName: "Blank Notebook",
            hfRepoID: nil,
            requiresHFToken: false,
            weightsGBByQuant: [.q8_0: 1.5, .q6_K: 1.5, .q4_K_M: 1.5],
            kvCacheGB: 0.5
        ),
        ComputeModelSpec(
            id: "nb-torch",
            recipe: .notebook,
            displayName: "PyTorch 2.6",
            hfRepoID: nil,
            requiresHFToken: false,
            weightsGBByQuant: [.q8_0: 4.0, .q6_K: 4.0, .q4_K_M: 4.0],
            kvCacheGB: 2.0
        ),
        ComputeModelSpec(
            id: "nb-vllm",
            recipe: .notebook,
            displayName: "vLLM Dev",
            hfRepoID: nil,
            requiresHFToken: false,
            weightsGBByQuant: [.q8_0: 6.5, .q6_K: 6.5, .q4_K_M: 6.5],
            kvCacheGB: 2.5
        )
    ]

    public static func model(id: String) -> ComputeModelSpec? {
        builtInModels.first { $0.id == id }
    }

    public static func models(for recipe: ComputeRecipe) -> [ComputeModelSpec] {
        builtInModels.filter { $0.recipe == recipe }
    }
}

/// User-saved custom Hugging Face model entry persisted across sessions.
public struct ComputeCustomModelEntry: Sendable, Equatable, Hashable, Codable, Identifiable {
    public let recipe: ComputeRecipe
    public let repoID: String
    public var displayName: String
    public let addedAt: Date

    public var id: String { "\(recipe.rawValue):\(repoID)" }

    /// Validates and normalizes a Hugging Face `org/repo` identifier.
    public static func normalizedRepoID(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2,
              !parts[0].isEmpty,
              !parts[1].isEmpty,
              !trimmed.contains(where: \.isWhitespace)
        else {
            return nil
        }
        return trimmed
    }

    public static func defaultDisplayName(for repoID: String) -> String {
        let trimmed = repoID.trimmingCharacters(in: .whitespacesAndNewlines)
        if let slash = trimmed.lastIndex(of: "/") {
            let suffix = String(trimmed[trimmed.index(after: slash)...])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !suffix.isEmpty {
                return suffix
            }
        }
        return trimmed
    }

    public init?(
        recipe: ComputeRecipe,
        repoID: String,
        displayName: String? = nil,
        addedAt: Date = Date()
    ) {
        guard recipe != .notebook, let normalized = Self.normalizedRepoID(repoID) else {
            return nil
        }
        let trimmedName = displayName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.recipe = recipe
        self.repoID = normalized
        self.displayName = trimmedName.isEmpty ? Self.defaultDisplayName(for: normalized) : trimmedName
        self.addedAt = addedAt
    }

    private enum CodingKeys: String, CodingKey {
        case recipe
        case repoID
        case displayName
        case addedAt
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let recipe = try container.decode(ComputeRecipe.self, forKey: .recipe)
        let rawRepo = try container.decode(String.self, forKey: .repoID)
        let rawName = try container.decodeIfPresent(String.self, forKey: .displayName)
        let addedAt = try container.decodeIfPresent(Date.self, forKey: .addedAt) ?? Date()
        guard let normalized = Self.normalizedRepoID(rawRepo), recipe != .notebook else {
            throw DecodingError.dataCorruptedError(
                forKey: .repoID,
                in: container,
                debugDescription: "Invalid custom model entry"
            )
        }
        let trimmedName = rawName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.recipe = recipe
        self.repoID = normalized
        self.displayName = trimmedName.isEmpty ? Self.defaultDisplayName(for: normalized) : trimmedName
        self.addedAt = addedAt
    }
}

/// Stable identifier keys for favorited built-in and custom compute models.
public enum ComputeModelFavoriteKey {
    public static func builtIn(_ modelID: String) -> String {
        "builtin:\(modelID.trimmingCharacters(in: .whitespacesAndNewlines))"
    }

    public static func custom(recipe: ComputeRecipe, repoID: String) -> String {
        "custom:\(recipe.rawValue):\(repoID.trimmingCharacters(in: .whitespacesAndNewlines))"
    }
}

/// Supported automatic GPU allocation retry intervals after transient capacity/refusal failures.
public enum ComputeAutoRetryInterval: Int, Sendable, Equatable, Hashable, Codable, CaseIterable, Identifiable {
    case seconds30 = 30
    case minute1 = 60
    case minutes2 = 120
    case minutes5 = 300

    public var id: Int { rawValue }
    public var seconds: Int { rawValue }
}

// MARK: - Port & Cost Guard Configuration

/// Port validation errors for local/remote tunnel forwarding.
/// Port 8080 is occupied by the Colab runtime proxy inside the VM and is strictly forbidden.
public enum ComputePortValidationError: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case reservedByColab8080
    case outOfRange
}

/// Persistent cost-guard and default exposure preferences.
public struct ComputeGuardsConfig: Sendable, Equatable, Hashable, Codable {
    public static let minRunMinutes: Int = 15
    public static let maxRunMinutesLimit: Int = 1_440
    public static let minIdleMinutes: Int = 5
    public static let maxIdleMinutes: Int = 1_440
    public static let minCloudflareMinutes: Int = 5
    public static let maxCloudflareMinutes: Int = 1_440

    public var maxRunMinutes: Int {
        didSet { maxRunMinutes = Self.clampRunMinutes(maxRunMinutes) }
    }
    public var balanceFloorCU: Double {
        didSet { balanceFloorCU = Self.sanitizeBalanceFloor(balanceFloorCU) }
    }
    public var defaultIdleMinutes: Int {
        didSet { defaultIdleMinutes = Self.clampIdleMinutes(defaultIdleMinutes) }
    }
    public var defaultCloudflareMinutes: Int {
        didSet { defaultCloudflareMinutes = Self.clampCloudflareMinutes(defaultCloudflareMinutes) }
    }

    public init(
        maxRunMinutes: Int = 120,
        balanceFloorCU: Double = 5.0,
        defaultIdleMinutes: Int = 30,
        defaultCloudflareMinutes: Int = 30
    ) {
        self.maxRunMinutes = Self.clampRunMinutes(maxRunMinutes)
        self.balanceFloorCU = Self.sanitizeBalanceFloor(balanceFloorCU)
        self.defaultIdleMinutes = Self.clampIdleMinutes(defaultIdleMinutes)
        self.defaultCloudflareMinutes = Self.clampCloudflareMinutes(defaultCloudflareMinutes)
    }

    private enum CodingKeys: String, CodingKey {
        case maxRunMinutes
        case balanceFloorCU
        case defaultIdleMinutes
        case defaultCloudflareMinutes
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let maxRun = try container.decodeIfPresent(Int.self, forKey: .maxRunMinutes) ?? 120
        let floor = try container.decodeIfPresent(Double.self, forKey: .balanceFloorCU) ?? 5.0
        let idle = try container.decodeIfPresent(Int.self, forKey: .defaultIdleMinutes) ?? 30
        let cf = try container.decodeIfPresent(Int.self, forKey: .defaultCloudflareMinutes) ?? 30
        self.init(
            maxRunMinutes: maxRun,
            balanceFloorCU: floor,
            defaultIdleMinutes: idle,
            defaultCloudflareMinutes: cf
        )
    }

    private static func clampRunMinutes(_ value: Int) -> Int {
        min(maxRunMinutesLimit, max(minRunMinutes, value))
    }

    private static func sanitizeBalanceFloor(_ value: Double) -> Double {
        value.isFinite ? max(0.0, value) : 0.0
    }

    private static func clampIdleMinutes(_ value: Int) -> Int {
        min(maxIdleMinutes, max(minIdleMinutes, value))
    }

    private static func clampCloudflareMinutes(_ value: Int) -> Int {
        min(maxCloudflareMinutes, max(minCloudflareMinutes, value))
    }
}

/// Persistent configuration for continuous incremental pull of remote Colab artifacts to local Mac storage.
public struct ComputeArtifactSyncConfig: Sendable, Equatable, Hashable, Codable {
    public static let minIntervalSeconds: Int = 30
    public static let maxIntervalSeconds: Int = 600
    public static let defaultIntervalSeconds: Int = 60
    public static let defaultFolderName: String = "Himalaya Compute"

    public var enabled: Bool
    public var intervalSeconds: Int {
        didSet { intervalSeconds = Self.clampInterval(intervalSeconds) }
    }
    public var localBaseDirectoryPath: String? {
        didSet { localBaseDirectoryPath = Self.normalizeDirectoryPath(localBaseDirectoryPath) }
    }

    public init(
        enabled: Bool = true,
        intervalSeconds: Int = ComputeArtifactSyncConfig.defaultIntervalSeconds,
        localBaseDirectoryPath: String? = nil
    ) {
        self.enabled = enabled
        self.intervalSeconds = Self.clampInterval(intervalSeconds)
        self.localBaseDirectoryPath = Self.normalizeDirectoryPath(localBaseDirectoryPath)
    }

    private enum CodingKeys: String, CodingKey {
        case enabled
        case intervalSeconds
        case localBaseDirectoryPath
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        let interval = try container.decodeIfPresent(Int.self, forKey: .intervalSeconds) ?? Self.defaultIntervalSeconds
        let path = try container.decodeIfPresent(String.self, forKey: .localBaseDirectoryPath)
        self.init(enabled: enabled, intervalSeconds: interval, localBaseDirectoryPath: path)
    }

    public func resolvedBaseDirectoryURL(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        if let custom = localBaseDirectoryPath, !custom.isEmpty {
            let expanded = NSString(string: custom).expandingTildeInPath
            return URL(fileURLWithPath: expanded, isDirectory: true)
        }
        return homeDirectory
            .appendingPathComponent("Downloads", isDirectory: true)
            .appendingPathComponent(Self.defaultFolderName, isDirectory: true)
    }

    /// Default remote artifact root for each recipe.
    /// LLM inference serves API traffic without file outputs and therefore returns `nil`.
    public static func defaultRemoteDirectory(for recipe: ComputeRecipe, driveMounted: Bool) -> String? {
        switch recipe {
        case .comfyui:
            return driveMounted ? "/content/drive/MyDrive/Himalaya/ComfyUI" : "/content/ComfyUI/output"
        case .notebook:
            return "/content"
        case .llm:
            return nil
        }
    }

    /// Default directory names pruned during remote artifact scanning so base model weights and
    /// system/mount directories are never duplicated onto local disk.
    public static func defaultExcludedDirectories(for recipe: ComputeRecipe) -> [String] {
        switch recipe {
        case .comfyui:
            return [
                "checkpoints", "models", "loras", "vae", "clip", "unet",
                "controlnet", "embeddings", "temp", ".git", "__pycache__", ".ipynb_checkpoints"
            ]
        case .notebook:
            return [
                "drive", "sample_data", "ComfyUI", ".config", ".cache",
                ".local", ".git", ".ipynb_checkpoints", "__pycache__", "lost+found"
            ]
        case .llm:
            return [".git", ".cache", "__pycache__"]
        }
    }

    /// Produces a safe single-component local subdirectory name for a session run.
    public static func sessionFolderName(recipe: ComputeRecipe, sessionName: String?, endpoint: String) -> String {
        let raw = (sessionName?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let sanitized = String(raw.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" })
            .trimmingCharacters(in: CharacterSet(charactersIn: "-_"))
        let stem = sanitized.isEmpty ? "session" : String(sanitized.prefix(48))
        return "\(recipe.rawValue)-\(stem)"
    }

    private static func clampInterval(_ value: Int) -> Int {
        min(maxIntervalSeconds, max(minIntervalSeconds, value))
    }

    private static func normalizeDirectoryPath(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}

/// Complete declarative draft edited inside the V9 sentence composer.
public struct ComputeDraftConfig: Sendable, Equatable, Hashable, Codable {
    public static let minAllowedPort: Int = 1024
    public static let maxAllowedPort: Int = 65535
    public static let forbiddenColabRuntimePort: Int = 8080

    public var recipe: ComputeRecipe
    public var accelerator: ColabAccelerator
    public var require80GB: Bool
    public var requestHighMem: Bool
    public var modelID: String
    public var customModelRepoID: String? {
        didSet { customModelRepoID = Self.normalizeCustomRepoID(customModelRepoID) }
    }
    public var quantization: QuantizationPreset
    public var mountDrive: Bool
    public var localPort: Int
    public var enableCloudflareTunnel: Bool
    public var cloudflareExposureMinutes: Int {
        didSet { cloudflareExposureMinutes = Self.clampCloudflareMinutes(cloudflareExposureMinutes) }
    }
    public var idleShutdownMinutes: Int {
        didSet { idleShutdownMinutes = Self.clampIdleMinutes(idleShutdownMinutes) }
    }
    public var saveBeforeShutdown: Bool

    public init(
        recipe: ComputeRecipe,
        accelerator: ColabAccelerator,
        require80GB: Bool,
        requestHighMem: Bool = false,
        modelID: String,
        customModelRepoID: String? = nil,
        quantization: QuantizationPreset = .auto,
        mountDrive: Bool = true,
        localPort: Int,
        enableCloudflareTunnel: Bool = false,
        cloudflareExposureMinutes: Int = 30,
        idleShutdownMinutes: Int = 30,
        saveBeforeShutdown: Bool = true
    ) {
        self.recipe = recipe
        self.accelerator = accelerator
        self.require80GB = require80GB
        self.requestHighMem = requestHighMem
        self.modelID = modelID
        self.customModelRepoID = Self.normalizeCustomRepoID(customModelRepoID)
        self.quantization = quantization
        self.mountDrive = mountDrive
        self.localPort = localPort
        self.enableCloudflareTunnel = enableCloudflareTunnel
        self.cloudflareExposureMinutes = Self.clampCloudflareMinutes(cloudflareExposureMinutes)
        self.idleShutdownMinutes = Self.clampIdleMinutes(idleShutdownMinutes)
        self.saveBeforeShutdown = saveBeforeShutdown
    }

    private enum CodingKeys: String, CodingKey {
        case recipe
        case accelerator
        case require80GB
        case requestHighMem
        case modelID
        case customModelRepoID
        case quantization
        case mountDrive
        case localPort
        case enableCloudflareTunnel
        case cloudflareExposureMinutes
        case idleShutdownMinutes
        case saveBeforeShutdown
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let recipe = try container.decode(ComputeRecipe.self, forKey: .recipe)
        let accelerator = try container.decode(ColabAccelerator.self, forKey: .accelerator)
        let require80GB = try container.decodeIfPresent(Bool.self, forKey: .require80GB) ?? recipe.defaultRequire80GB
        let requestHighMem = try container.decodeIfPresent(Bool.self, forKey: .requestHighMem) ?? false
        let modelID = try container.decodeIfPresent(String.self, forKey: .modelID) ?? recipe.defaultModelID
        let customModelRepoID = try container.decodeIfPresent(String.self, forKey: .customModelRepoID)
        let quantization = try container.decodeIfPresent(QuantizationPreset.self, forKey: .quantization) ?? .auto
        let mountDrive = try container.decodeIfPresent(Bool.self, forKey: .mountDrive) ?? true
        let localPort = try container.decodeIfPresent(Int.self, forKey: .localPort) ?? recipe.defaultLocalPort
        let enableCloudflareTunnel = try container.decodeIfPresent(Bool.self, forKey: .enableCloudflareTunnel) ?? false
        let cloudflareExposureMinutes = try container.decodeIfPresent(Int.self, forKey: .cloudflareExposureMinutes) ?? 30
        let idleShutdownMinutes = try container.decodeIfPresent(Int.self, forKey: .idleShutdownMinutes) ?? 30
        let saveBeforeShutdown = try container.decodeIfPresent(Bool.self, forKey: .saveBeforeShutdown) ?? true
        self.init(
            recipe: recipe,
            accelerator: accelerator,
            require80GB: require80GB,
            requestHighMem: requestHighMem,
            modelID: modelID,
            customModelRepoID: customModelRepoID,
            quantization: quantization,
            mountDrive: mountDrive,
            localPort: localPort,
            enableCloudflareTunnel: enableCloudflareTunnel,
            cloudflareExposureMinutes: cloudflareExposureMinutes,
            idleShutdownMinutes: idleShutdownMinutes,
            saveBeforeShutdown: saveBeforeShutdown
        )
    }

    private static func normalizeCustomRepoID(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func clampCloudflareMinutes(_ value: Int) -> Int {
        min(ComputeGuardsConfig.maxCloudflareMinutes, max(ComputeGuardsConfig.minCloudflareMinutes, value))
    }

    private static func clampIdleMinutes(_ value: Int) -> Int {
        min(ComputeGuardsConfig.maxIdleMinutes, max(ComputeGuardsConfig.minIdleMinutes, value))
    }

    public static func defaultConfig(
        for recipe: ComputeRecipe,
        guards: ComputeGuardsConfig = ComputeGuardsConfig()
    ) -> ComputeDraftConfig {
        ComputeDraftConfig(
            recipe: recipe,
            accelerator: recipe.defaultAccelerator,
            require80GB: recipe.defaultRequire80GB,
            requestHighMem: false,
            modelID: recipe.defaultModelID,
            customModelRepoID: nil,
            quantization: .auto,
            mountDrive: true,
            localPort: recipe.defaultLocalPort,
            enableCloudflareTunnel: false,
            cloudflareExposureMinutes: guards.defaultCloudflareMinutes,
            idleShutdownMinutes: guards.defaultIdleMinutes,
            saveBeforeShutdown: true
        )
    }

    public static func validatePort(_ port: Int) -> ComputePortValidationError? {
        if port == forbiddenColabRuntimePort {
            return .reservedByColab8080
        }
        if port < minAllowedPort || port > maxAllowedPort {
            return .outOfRange
        }
        return nil
    }

    public var portValidationError: ComputePortValidationError? {
        Self.validatePort(localPort)
    }

    public var isPortValid: Bool {
        portValidationError == nil
    }

    /// Strict 80 GB pool filtering only applies to A100.
    public var effectiveRequire80GB: Bool {
        accelerator.supports80GBStrictFilter && require80GB
    }

    /// G4 and H100 NEVER pass `--high-mem`.
    public var effectiveHighMem: Bool {
        accelerator.effectiveHighMemFlag(requested: requestHighMem)
    }

    /// Saving artifacts before shutdown requires Drive to be mounted.
    public var effectiveSaveBeforeShutdown: Bool {
        mountDrive && saveBeforeShutdown
    }
}

// MARK: - Accounts, Usage, Sessions & History

/// Summary of an isolated Google Colab account slot managed by Himalaya.
public struct ComputeAccountSummary: Sendable, Equatable, Hashable, Codable, Identifiable {
    public let id: String
    public let email: String
    public var isActive: Bool
    public var isExpired: Bool
    public var lastKnownBalanceCU: Double?
    public var lastSyncedAt: Date?

    public init(
        id: String,
        email: String,
        isActive: Bool,
        isExpired: Bool,
        lastKnownBalanceCU: Double? = nil,
        lastSyncedAt: Date? = nil
    ) {
        self.id = id
        self.email = email
        self.isActive = isActive
        self.isExpired = isExpired
        self.lastKnownBalanceCU = lastKnownBalanceCU
        self.lastSyncedAt = lastSyncedAt
    }
}

/// Point-in-time snapshot parsed from `colab usage`.
public struct ComputeUsageSnapshot: Sendable, Equatable, Hashable, Codable {
    public let balanceCU: Double
    public let usageRateCUPerHour: Double
    public let activeAssignments: Int
    public let fetchedAt: Date

    public init(
        balanceCU: Double,
        usageRateCUPerHour: Double,
        activeAssignments: Int,
        fetchedAt: Date
    ) {
        self.balanceCU = balanceCU
        self.usageRateCUPerHour = usageRateCUPerHour
        self.activeAssignments = activeAssignments
        self.fetchedAt = fetchedAt
    }
}

/// Provenance of a remote Colab assignment reported by `colab sessions`.
public enum ColabSessionOrigin: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    /// Started and tracked in Himalaya's isolated account state file.
    case managedByHimalaya
    /// Started outside Himalaya in the Colab web browser.
    case externalBrowser
    /// Started outside Himalaya via a local or remote terminal CLI.
    case externalTerminal
    /// Unnamed server assignment (`[?]`) with no local session entry.
    case unnamedExternal
}

/// A remote Colab runtime assignment discovered under an account.
public struct ColabServerSession: Sendable, Equatable, Hashable, Codable, Identifiable {
    public var id: String { endpoint }
    public let endpoint: String
    public let sessionName: String?
    public let accelerator: ColabAccelerator?
    public let hardwareLabel: String
    public let isHighMem: Bool
    public let origin: ColabSessionOrigin
    public let estimatedCUPerHour: Double
    public let ageMinutes: Int?
    public let accountID: String

    public init(
        endpoint: String,
        sessionName: String?,
        accelerator: ColabAccelerator?,
        hardwareLabel: String,
        isHighMem: Bool,
        origin: ColabSessionOrigin,
        estimatedCUPerHour: Double,
        ageMinutes: Int?,
        accountID: String
    ) {
        self.endpoint = endpoint
        self.sessionName = sessionName
        self.accelerator = accelerator
        self.hardwareLabel = hardwareLabel
        self.isHighMem = isHighMem
        self.origin = origin
        self.estimatedCUPerHour = estimatedCUPerHour
        self.ageMinutes = ageMinutes
        self.accountID = accountID
    }

    public var isExternal: Bool {
        origin != .managedByHimalaya
    }

    public var isUnnamed: Bool {
        sessionName == nil || origin == .unnamedExternal
    }
}

/// Outcome recorded in the recent runs history list.
public enum ComputeRunOutcome: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case stoppedAndSaved
    case stoppedWithoutSaving
    case idleAutoStoppedAndSaved
    case idleAutoStoppedWithoutSaving
    case balanceFloorStopped
    case maxRunLimitStopped
    case sessionLost
    case cancelled
}

/// Persisted record of a completed compute session.
public struct ComputeRunHistoryEntry: Sendable, Equatable, Hashable, Codable, Identifiable {
    public let id: UUID
    public let title: String
    public let startedAt: Date
    public let durationSeconds: Int
    public let estimatedCostCU: Double
    public let outcome: ComputeRunOutcome
    public let recipe: ComputeRecipe
    public let draftSnapshot: ComputeDraftConfig
    /// Takeover runs are non-loadable records in the recent runs list.
    public let wasExternalTakeover: Bool
    public let externalEndpoint: String?

    public init(
        id: UUID = UUID(),
        title: String,
        startedAt: Date,
        durationSeconds: Int,
        estimatedCostCU: Double,
        outcome: ComputeRunOutcome,
        recipe: ComputeRecipe,
        draftSnapshot: ComputeDraftConfig,
        wasExternalTakeover: Bool = false,
        externalEndpoint: String? = nil
    ) {
        self.id = id
        self.title = title
        self.startedAt = startedAt
        self.durationSeconds = max(0, durationSeconds)
        self.estimatedCostCU = estimatedCostCU.isFinite ? max(0.0, estimatedCostCU) : 0.0
        self.outcome = outcome
        self.recipe = recipe
        self.draftSnapshot = draftSnapshot
        self.wasExternalTakeover = wasExternalTakeover
        if let trimmed = externalEndpoint?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
            self.externalEndpoint = trimmed
        } else {
            self.externalEndpoint = nil
        }
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case title
        case startedAt
        case durationSeconds
        case estimatedCostCU
        case outcome
        case recipe
        case draftSnapshot
        case wasExternalTakeover
        case externalEndpoint
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let id = try container.decode(UUID.self, forKey: .id)
        let title = try container.decode(String.self, forKey: .title)
        let startedAt = try container.decode(Date.self, forKey: .startedAt)
        let durationSeconds = try container.decode(Int.self, forKey: .durationSeconds)
        let estimatedCostCU = try container.decode(Double.self, forKey: .estimatedCostCU)
        let outcome = try container.decode(ComputeRunOutcome.self, forKey: .outcome)
        let recipe = try container.decode(ComputeRecipe.self, forKey: .recipe)
        let draftSnapshot = try container.decode(ComputeDraftConfig.self, forKey: .draftSnapshot)
        let wasExternalTakeover = try container.decodeIfPresent(Bool.self, forKey: .wasExternalTakeover) ?? false
        let externalEndpoint = try container.decodeIfPresent(String.self, forKey: .externalEndpoint)
        self.init(
            id: id,
            title: title,
            startedAt: startedAt,
            durationSeconds: durationSeconds,
            estimatedCostCU: estimatedCostCU,
            outcome: outcome,
            recipe: recipe,
            draftSnapshot: draftSnapshot,
            wasExternalTakeover: wasExternalTakeover,
            externalEndpoint: externalEndpoint
        )
    }

    public var canLoadIntoComposer: Bool {
        !wasExternalTakeover
    }
}

// MARK: - Config Center Check Items & Statuses

/// Configuration center navigation pane.
public enum ComputeConfigPane: String, Sendable, Equatable, Hashable, Codable, CaseIterable, Identifiable {
    case account
    case keysAndPublic
    case networkAndEnv
    case costGuards

    public var id: String { rawValue }
}

/// The 7 preflight diagnostic check items shown in the Configuration & Credentials center.
public enum ComputeCheckItemID: String, Sendable, Equatable, Hashable, Codable, CaseIterable, Identifiable {
    case account
    case hfToken
    case cfToken
    case sshKey
    case proxy
    case cliToolchain
    case keyring

    public var id: String { rawValue }

    public var pane: ComputeConfigPane {
        switch self {
        case .account:
            return .account
        case .hfToken, .cfToken, .sshKey:
            return .keysAndPublic
        case .proxy, .cliToolchain, .keyring:
            return .networkAndEnv
        }
    }

    /// Cloudflare credentials are optional (Quick Tunnel fallback).
    public var isOptional: Bool {
        self == .cfToken
    }
}

/// Structured failure reason for a single check item (finite domain for formal verification).
public enum ComputeCheckFailureKind: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case missing
    case expired
    case invalid
    case locked
    case offline
    case missingPySocks
    case rsaOnlyKey
    case unavailable
    case timeout
}

/// Explicit per-item check status (fail-closed: starts `.unchecked`, never falsely green).
public enum ComputeCheckStatus: Sendable, Equatable, Hashable, Codable {
    case unchecked
    case checking
    case passed
    case failed(ComputeCheckFailureKind)
    case optionalUnset

    public var isPassed: Bool {
        self == .passed
    }

    public var isChecking: Bool {
        self == .checking
    }

    public var isUnchecked: Bool {
        self == .unchecked
    }

    public var isOptionalUnset: Bool {
        self == .optionalUnset
    }

    public var isFailed: Bool {
        if case .failed = self {
            return true
        }
        return false
    }

    public var isTimedOut: Bool {
        self == .failed(.timeout)
    }

    public var failureKind: ComputeCheckFailureKind? {
        if case .failed(let kind) = self {
            return kind
        }
        return nil
    }
}

// MARK: - Two-Stage VRAM Estimator

/// Which stage of GPU VRAM knowledge produced an estimate.
public enum ComputeVRAMEstimationPhase: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    /// Pre-allocation estimate using nominal or conservative worst-case GPU capacity (e.g. A100 40 GB).
    case preAllocationEstimate
    /// Post-allocation verification grounded in real `nvidia-smi` memory reporting.
    case measuredNvidiaSMI
}

/// Detailed VRAM allocation breakdown when model metadata is available.
public struct ComputeVRAMBreakdown: Sendable, Equatable, Hashable, Codable {
    public let selectedQuantization: QuantizationPreset
    public let weightsGB: Double
    public let kvCacheGB: Double
    public let systemOverheadGB: Double
    public let requiredGB: Double
    public let capacityGB: Double
    public let freeGB: Double
    public let overflowGB: Double
    public let fits: Bool
    public let isConservativeWorstCase: Bool
    public let phase: ComputeVRAMEstimationPhase
    public let estimatedCUPerHour: Double

    public init(
        selectedQuantization: QuantizationPreset,
        weightsGB: Double,
        kvCacheGB: Double,
        systemOverheadGB: Double,
        requiredGB: Double,
        capacityGB: Double,
        freeGB: Double,
        overflowGB: Double,
        fits: Bool,
        isConservativeWorstCase: Bool,
        phase: ComputeVRAMEstimationPhase,
        estimatedCUPerHour: Double
    ) {
        self.selectedQuantization = selectedQuantization
        self.weightsGB = weightsGB
        self.kvCacheGB = kvCacheGB
        self.systemOverheadGB = systemOverheadGB
        self.requiredGB = requiredGB
        self.capacityGB = capacityGB
        self.freeGB = freeGB
        self.overflowGB = overflowGB
        self.fits = fits
        self.isConservativeWorstCase = isConservativeWorstCase
        self.phase = phase
        self.estimatedCUPerHour = estimatedCUPerHour
    }
}

/// Result of two-stage VRAM estimation.
public enum ComputeVRAMEstimate: Sendable, Equatable, Hashable, Codable {
    case estimated(ComputeVRAMBreakdown)
    /// Returned when model metadata is absent or incomplete; UI degrades to a striped bar and requires confirmation.
    case unknown(
        capacityGB: Double,
        isConservativeWorstCase: Bool,
        phase: ComputeVRAMEstimationPhase,
        estimatedCUPerHour: Double
    )

    public var isUnknown: Bool {
        if case .unknown = self { return true }
        return false
    }

    public var breakdown: ComputeVRAMBreakdown? {
        if case .estimated(let value) = self { return value }
        return nil
    }

    public var capacityGB: Double {
        switch self {
        case .estimated(let breakdown): return breakdown.capacityGB
        case .unknown(let capacityGB, _, _, _): return capacityGB
        }
    }

    public var isConservativeWorstCase: Bool {
        switch self {
        case .estimated(let breakdown): return breakdown.isConservativeWorstCase
        case .unknown(_, let isConservativeWorstCase, _, _): return isConservativeWorstCase
        }
    }

    public var phase: ComputeVRAMEstimationPhase {
        switch self {
        case .estimated(let breakdown): return breakdown.phase
        case .unknown(_, _, let phase, _): return phase
        }
    }

    public var estimatedCUPerHour: Double {
        switch self {
        case .estimated(let breakdown): return breakdown.estimatedCUPerHour
        case .unknown(_, _, _, let rate): return rate
        }
    }
}

/// Pure deterministic two-stage VRAM estimator (conservative 40 GB A100 pre-flight + `nvidia-smi` measured).
public enum ComputeVRAMEstimator {
    public static let systemOverheadGB: Double = 1.2
    public static let autoQuantSafetyHeadroomRatio: Double = 0.96

    public static func estimate(
        config: ComputeDraftConfig,
        model: ComputeModelSpec?,
        actualMeasuredVRAMGB: Double? = nil
    ) -> ComputeVRAMEstimate {
        let rate = config.accelerator.estimatedCUPerHour

        let phase: ComputeVRAMEstimationPhase
        let isConservativeWorstCase: Bool
        let capacityGB: Double

        if let measured = actualMeasuredVRAMGB, measured.isFinite, measured > 0 {
            phase = .measuredNvidiaSMI
            isConservativeWorstCase = false
            capacityGB = roundTenth(measured)
        } else {
            phase = .preAllocationEstimate
            let conservative = config.accelerator.supports80GBStrictFilter && !config.effectiveRequire80GB
            isConservativeWorstCase = conservative
            capacityGB = conservative
                ? config.accelerator.conservativeWorstCaseVRAMGB
                : config.accelerator.nominalVRAMGB
        }

        guard let model,
              model.recipe == config.recipe,
              let weightsByQuant = model.weightsGBByQuant,
              let kvCacheGB = model.kvCacheGB,
              kvCacheGB.isFinite,
              kvCacheGB >= 0
        else {
            return .unknown(
                capacityGB: capacityGB,
                isConservativeWorstCase: isConservativeWorstCase,
                phase: phase,
                estimatedCUPerHour: rate
            )
        }

        let availableConcrete = QuantizationPreset.concretePresets.filter { preset in
            guard let value = weightsByQuant[preset] else { return false }
            return value.isFinite && value > 0
        }
        guard !availableConcrete.isEmpty else {
            return .unknown(
                capacityGB: capacityGB,
                isConservativeWorstCase: isConservativeWorstCase,
                phase: phase,
                estimatedCUPerHour: rate
            )
        }

        let selectedQuant: QuantizationPreset
        if config.recipe != .llm || config.quantization == .auto {
            selectedQuant = availableConcrete.first { preset in
                guard let weights = weightsByQuant[preset] else { return false }
                return weights + kvCacheGB + systemOverheadGB <= capacityGB * autoQuantSafetyHeadroomRatio
            } ?? availableConcrete.last!
        } else {
            selectedQuant = config.quantization
        }

        guard let weightsGB = weightsByQuant[selectedQuant],
              weightsGB.isFinite,
              weightsGB > 0
        else {
            return .unknown(
                capacityGB: capacityGB,
                isConservativeWorstCase: isConservativeWorstCase,
                phase: phase,
                estimatedCUPerHour: rate
            )
        }

        let requiredGB = roundTenth(weightsGB + kvCacheGB + systemOverheadGB)
        guard requiredGB.isFinite else {
            return .unknown(
                capacityGB: capacityGB,
                isConservativeWorstCase: isConservativeWorstCase,
                phase: phase,
                estimatedCUPerHour: rate
            )
        }
        let fits = requiredGB <= capacityGB
        let freeGB = fits ? roundTenth(max(0.0, capacityGB - requiredGB)) : 0.0
        let overflowGB = fits ? 0.0 : roundTenth(max(0.0, requiredGB - capacityGB))

        return .estimated(
            ComputeVRAMBreakdown(
                selectedQuantization: selectedQuant,
                weightsGB: roundTenth(weightsGB),
                kvCacheGB: roundTenth(kvCacheGB),
                systemOverheadGB: systemOverheadGB,
                requiredGB: requiredGB,
                capacityGB: capacityGB,
                freeGB: freeGB,
                overflowGB: overflowGB,
                fits: fits,
                isConservativeWorstCase: isConservativeWorstCase,
                phase: phase,
                estimatedCUPerHour: rate
            )
        )
    }

    /// Suggests the highest-fidelity alternative LLM quantization preset that fits the active capacity.
    public static func suggestedQuantizationFix(
        config: ComputeDraftConfig,
        model: ComputeModelSpec?,
        actualMeasuredVRAMGB: Double? = nil
    ) -> QuantizationPreset? {
        guard config.recipe == .llm,
              let model,
              model.recipe == config.recipe,
              let weightsByQuant = model.weightsGBByQuant,
              let kvCacheGB = model.kvCacheGB,
              kvCacheGB.isFinite,
              kvCacheGB >= 0
        else {
            return nil
        }

        let capacityGB = estimate(
            config: config,
            model: model,
            actualMeasuredVRAMGB: actualMeasuredVRAMGB
        ).capacityGB

        return QuantizationPreset.concretePresets.first { preset in
            guard preset != config.quantization,
                  let weights = weightsByQuant[preset],
                  weights.isFinite,
                  weights > 0
            else {
                return false
            }
            return roundTenth(weights + kvCacheGB + systemOverheadGB) <= capacityGB
        }
    }

    private static func roundTenth(_ value: Double) -> Double {
        (value * 10.0).rounded() / 10.0
    }
}

// MARK: - Fail-Closed Launch Gate

/// Status of the local SSH key inspected on disk (`~/.ssh/id_ed25519` / `id_ecdsa`).
public enum ComputeSSHKeyStatus: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case ed25519Ready
    case ecdsaReady
    case rsaOnly
    case missing

    public var isSupportedByColab: Bool {
        self == .ed25519Ready || self == .ecdsaReady
    }
}

/// Fail-closed blocking reasons surfaced in the single stage-footer reason slot.
public enum ComputeBlockReason: Sendable, Equatable, Hashable, Codable {
    case networkOffline
    case socks5MissingPySocks
    case cliToolchainUnavailable
    case keyringLocked
    case noActiveAccount
    case accountExpired
    case sshKeyUnsupported(ComputeSSHKeyStatus)
    case missingHFToken(modelName: String)
    case invalidPort(ComputePortValidationError)
    case balanceUnknown(floorCU: Double)
    case balanceBelowFloor(balanceCU: Double, floorCU: Double)
    case insufficientVRAM(
        requiredGB: Double,
        capacityGB: Double,
        suggestedQuant: QuantizationPreset?,
        canLock80GB: Bool,
        canUpgradeToA100: Bool
    )

    /// Returns `true` when `.insufficientVRAM` exceeds current capacity yet fits within `.g4` (96 GB).
    public var canUpgradeToG4: Bool {
        guard case .insufficientVRAM(let requiredGB, let capacityGB, _, _, _) = self,
              requiredGB.isFinite, capacityGB.isFinite else {
            return false
        }
        return capacityGB < ColabAccelerator.g4.nominalVRAMGB
            && requiredGB <= ColabAccelerator.g4.nominalVRAMGB
    }

    /// Recommends the smallest-capacity upgrade accelerator (`.a100` 80 GB or `.g4` 96 GB) that fits
    /// `requiredGB`, or `nil` when no Colab accelerator can fit the workload.
    public var recommendedUpgradeAccelerator: ColabAccelerator? {
        guard case .insufficientVRAM(let requiredGB, let capacityGB, _, let canLock80GB, let canUpgradeToA100) = self,
              requiredGB.isFinite, capacityGB.isFinite else {
            return nil
        }
        if canLock80GB || canUpgradeToA100 {
            return .a100
        }
        if capacityGB < ColabAccelerator.g4.nominalVRAMGB
            && requiredGB <= ColabAccelerator.g4.nominalVRAMGB {
            return .g4
        }
        return nil
    }
}

/// Priority-ordered launch gate verdict (blockers > unknown-VRAM confirmation > normal estimate).
public enum ComputeLaunchGateVerdict: Sendable, Equatable, Hashable, Codable {
    case ready(estimatedCUPerHour: Double, estimatedRunnableSeconds: Int?)
    case requiresUnknownVRAMConfirmation(estimatedCUPerHour: Double, estimatedRunnableSeconds: Int?)
    case blocked(ComputeBlockReason)

    public var isBlocked: Bool {
        if case .blocked = self { return true }
        return false
    }

    public var requiresConfirmation: Bool {
        if case .requiresUnknownVRAMConfirmation = self { return true }
        return false
    }

    public var blockReason: ComputeBlockReason? {
        if case .blocked(let reason) = self { return reason }
        return nil
    }
}

/// Snapshot of runtime prerequisites evaluated fail-closed before launching a session.
public struct ComputeGateInput: Sendable, Equatable, Hashable {
    public let config: ComputeDraftConfig
    public let model: ComputeModelSpec?
    public let guards: ComputeGuardsConfig
    public let activeAccount: ComputeAccountSummary?
    public let isNetworkOnline: Bool
    public let requiresPySocksForProxy: Bool
    public let hasPySocks: Bool
    public let isCLIToolchainAvailable: Bool
    public let isKeyringUnlocked: Bool
    public let sshKeyStatus: ComputeSSHKeyStatus
    public let hasHFToken: Bool

    public init(
        config: ComputeDraftConfig,
        model: ComputeModelSpec?,
        guards: ComputeGuardsConfig,
        activeAccount: ComputeAccountSummary?,
        isNetworkOnline: Bool,
        requiresPySocksForProxy: Bool = false,
        hasPySocks: Bool = true,
        isCLIToolchainAvailable: Bool = true,
        isKeyringUnlocked: Bool,
        sshKeyStatus: ComputeSSHKeyStatus,
        hasHFToken: Bool
    ) {
        self.config = config
        self.model = model
        self.guards = guards
        self.activeAccount = activeAccount
        self.isNetworkOnline = isNetworkOnline
        self.requiresPySocksForProxy = requiresPySocksForProxy
        self.hasPySocks = hasPySocks
        self.isCLIToolchainAvailable = isCLIToolchainAvailable
        self.isKeyringUnlocked = isKeyringUnlocked
        self.sshKeyStatus = sshKeyStatus
        self.hasHFToken = hasHFToken
    }
}

/// Deterministic fail-closed launch gate evaluator.
public enum ComputeLaunchGateEvaluator {
    /// Recommends the smallest supported accelerator strictly larger than current capacity that fits
    /// `requiredGB` (covering `.l4` 24 GB, `.a100` 80 GB, and `.g4` 96 GB), or `nil` if none fit.
    public static func recommendedUpgradeAccelerator(
        for requiredGB: Double,
        current: ColabAccelerator,
        require80GB: Bool
    ) -> ColabAccelerator? {
        guard requiredGB.isFinite, requiredGB > 0 else { return nil }
        let currentEffectiveCapacity = (current == .a100 && !require80GB)
            ? current.conservativeWorstCaseVRAMGB
            : current.nominalVRAMGB
        if current == .a100 && !require80GB && requiredGB <= ColabAccelerator.a100.nominalVRAMGB {
            return .a100
        }
        let candidates: [ColabAccelerator] = [.l4, .a100, .g4]
        return candidates.first { candidate in
            candidate.nominalVRAMGB > currentEffectiveCapacity && requiredGB <= candidate.nominalVRAMGB
        }
    }

    public static func evaluate(_ input: ComputeGateInput) -> ComputeLaunchGateVerdict {
        if !input.isNetworkOnline {
            return .blocked(.networkOffline)
        }
        if !input.isCLIToolchainAvailable {
            return .blocked(.cliToolchainUnavailable)
        }
        if input.requiresPySocksForProxy && !input.hasPySocks {
            return .blocked(.socks5MissingPySocks)
        }
        if !input.isKeyringUnlocked {
            return .blocked(.keyringLocked)
        }
        guard let account = input.activeAccount else {
            return .blocked(.noActiveAccount)
        }
        if account.isExpired {
            return .blocked(.accountExpired)
        }
        if !input.sshKeyStatus.isSupportedByColab {
            return .blocked(.sshKeyUnsupported(input.sshKeyStatus))
        }

        // Enforce `model.recipe == config.recipe`; a cross-recipe model spec must never pass as ready.
        let matchingModel: ComputeModelSpec? = {
            guard let model = input.model, model.recipe == input.config.recipe else {
                return nil
            }
            return model
        }()

        if let model = matchingModel, model.requiresHFToken && !input.hasHFToken {
            return .blocked(.missingHFToken(modelName: model.displayName))
        }
        if let portError = input.config.portValidationError {
            return .blocked(.invalidPort(portError))
        }

        let floorCU = input.guards.balanceFloorCU.isFinite ? max(0.0, input.guards.balanceFloorCU) : 0.0
        if let balance = account.lastKnownBalanceCU {
            if !balance.isFinite {
                // Fail-closed: NaN or ±Infinity balance must never bypass floor protection or trap Int(...).
                return .blocked(.balanceBelowFloor(balanceCU: 0.0, floorCU: floorCU))
            }
            if balance <= floorCU {
                return .blocked(.balanceBelowFloor(balanceCU: balance, floorCU: floorCU))
            }
        } else if floorCU > 0.0 {
            // Fail-closed: when balance floor protection is enabled, an unsynced/unknown balance MUST block launch.
            return .blocked(.balanceUnknown(floorCU: floorCU))
        }

        let estimate = ComputeVRAMEstimator.estimate(config: input.config, model: matchingModel)
        let rate = estimate.estimatedCUPerHour
        let runnableSeconds: Int?
        if let balance = account.lastKnownBalanceCU,
           balance.isFinite,
           rate.isFinite,
           rate > 0 {
            let usableCU = max(0.0, balance - floorCU)
            let rawSeconds = (usableCU / rate) * 3600.0
            if !rawSeconds.isFinite || rawSeconds >= Double(Int.max) {
                runnableSeconds = Int.max
            } else if rawSeconds <= 0.0 {
                runnableSeconds = 0
            } else {
                runnableSeconds = Int(rawSeconds)
            }
        } else {
            runnableSeconds = nil
        }

        switch estimate {
        case .unknown:
            return .requiresUnknownVRAMConfirmation(
                estimatedCUPerHour: rate,
                estimatedRunnableSeconds: runnableSeconds
            )

        case .estimated(let breakdown):
            if !breakdown.fits {
                let suggestedQuant = ComputeVRAMEstimator.suggestedQuantizationFix(
                    config: input.config,
                    model: matchingModel
                )
                let canLock80GB = input.config.accelerator == .a100
                    && !input.config.effectiveRequire80GB
                    && breakdown.requiredGB <= ColabAccelerator.a100.nominalVRAMGB
                let canUpgradeToA100 = !canLock80GB
                    && input.config.accelerator.nominalVRAMGB < ColabAccelerator.a100.nominalVRAMGB
                    && breakdown.requiredGB <= ColabAccelerator.a100.nominalVRAMGB
                return .blocked(
                    .insufficientVRAM(
                        requiredGB: breakdown.requiredGB,
                        capacityGB: breakdown.capacityGB,
                        suggestedQuant: suggestedQuant,
                        canLock80GB: canLock80GB,
                        canUpgradeToA100: canUpgradeToA100
                    )
                )
            }
            return .ready(
                estimatedCUPerHour: rate,
                estimatedRunnableSeconds: runnableSeconds
            )
        }
    }
}

// MARK: - Cross-Layer Backend Service Protocol & Transfer Types

/// Toolchain probe summary returned by `ComputeBackendService.inspectToolchain`.
public struct ComputeToolchainReport: Sendable, Equatable, Hashable, Codable {
    public let colabExecutablePath: String?
    public let cliPythonPath: String?
    public let colabVersion: String?
    public let hasPySocks: Bool
    public let cloudflaredPath: String?
    public let sshKeyStatus: ComputeSSHKeyStatus
    public let isKeyringAvailable: Bool

    public init(
        colabExecutablePath: String?,
        cliPythonPath: String?,
        colabVersion: String?,
        hasPySocks: Bool,
        cloudflaredPath: String?,
        sshKeyStatus: ComputeSSHKeyStatus,
        isKeyringAvailable: Bool
    ) {
        self.colabExecutablePath = colabExecutablePath
        self.cliPythonPath = cliPythonPath
        self.colabVersion = colabVersion
        self.hasPySocks = hasPySocks
        self.cloudflaredPath = cloudflaredPath
        self.sshKeyStatus = sshKeyStatus
        self.isKeyringAvailable = isKeyringAvailable
    }

    public var isColabCLIReady: Bool {
        colabExecutablePath != nil && cliPythonPath != nil
    }
}

/// Interactive OAuth URL generated by a hosted `colab whoami` session.
public struct ComputeOAuthBeginResult: Sendable, Equatable, Hashable {
    public let authorizationURL: URL
    public let sessionToken: String

    public init(authorizationURL: URL, sessionToken: String) {
        self.authorizationURL = authorizationURL
        self.sessionToken = sessionToken
    }
}

/// Request payload for allocating a new Colab runtime.
public struct ComputeAllocationRequest: Sendable, Equatable, Hashable, Codable {
    public let accountID: String
    public let sessionName: String
    public let accelerator: ColabAccelerator
    public let requestHighMem: Bool
    public let require80GB: Bool

    public init(
        accountID: String,
        sessionName: String,
        accelerator: ColabAccelerator,
        requestHighMem: Bool,
        require80GB: Bool
    ) {
        self.accountID = accountID
        self.sessionName = sessionName
        self.accelerator = accelerator
        self.requestHighMem = accelerator.effectiveHighMemFlag(requested: requestHighMem)
        self.require80GB = accelerator.supports80GBStrictFilter && require80GB
    }

    private enum CodingKeys: String, CodingKey {
        case accountID
        case sessionName
        case accelerator
        case requestHighMem
        case require80GB
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let accountID = try container.decode(String.self, forKey: .accountID)
        let sessionName = try container.decode(String.self, forKey: .sessionName)
        let accelerator = try container.decode(ColabAccelerator.self, forKey: .accelerator)
        let requestHighMem = try container.decodeIfPresent(Bool.self, forKey: .requestHighMem) ?? false
        let require80GB = try container.decodeIfPresent(Bool.self, forKey: .require80GB) ?? false
        self.init(
            accountID: accountID,
            sessionName: sessionName,
            accelerator: accelerator,
            requestHighMem: requestHighMem,
            require80GB: require80GB
        )
    }
}

/// Verified runtime allocation result (including `nvidia-smi` measured VRAM).
public struct ComputeAllocationResult: Sendable, Equatable, Hashable, Codable {
    public let endpoint: String
    public let sessionName: String
    public let accelerator: ColabAccelerator
    public let measuredVRAMGB: Double
    public let isHighMem: Bool

    public init(
        endpoint: String,
        sessionName: String,
        accelerator: ColabAccelerator,
        measuredVRAMGB: Double,
        isHighMem: Bool
    ) {
        self.endpoint = endpoint
        self.sessionName = sessionName
        self.accelerator = accelerator
        self.measuredVRAMGB = measuredVRAMGB
        self.isHighMem = isHighMem
    }
}

/// Interactive Drive consent link surfaced by the Drive bridge script.
public struct ComputeDriveMountChallenge: Sendable, Equatable, Hashable {
    public let authorizationURL: URL
    public let expiresAt: Date

    public init(authorizationURL: URL, expiresAt: Date) {
        self.authorizationURL = authorizationURL
        self.expiresAt = expiresAt
    }
}

/// Verified Drive mount result grounded in `/proc/mounts` `fuse.drive` AND real `MyDrive` directory presence.
/// Prevents false-green on Colab's empty timeout `fuse.drive` mount.
public struct ComputeDriveMountResult: Sendable, Equatable, Hashable, Codable {
    public let isMounted: Bool
    public let mountPoint: String?
    public let verifiedViaProcMounts: Bool
    public let hasMyDriveDirectory: Bool

    public init(
        isMounted: Bool,
        mountPoint: String?,
        verifiedViaProcMounts: Bool,
        hasMyDriveDirectory: Bool
    ) {
        self.isMounted = isMounted && verifiedViaProcMounts && hasMyDriveDirectory
        self.mountPoint = self.isMounted ? mountPoint : nil
        self.verifiedViaProcMounts = verifiedViaProcMounts
        self.hasMyDriveDirectory = hasMyDriveDirectory
    }

    private enum CodingKeys: String, CodingKey {
        case isMounted
        case mountPoint
        case verifiedViaProcMounts
        case hasMyDriveDirectory
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let isMounted = try container.decode(Bool.self, forKey: .isMounted)
        let mountPoint = try container.decodeIfPresent(String.self, forKey: .mountPoint)
        let verifiedViaProcMounts = try container.decode(Bool.self, forKey: .verifiedViaProcMounts)
        let hasMyDriveDirectory = try container.decode(Bool.self, forKey: .hasMyDriveDirectory)
        self.init(
            isMounted: isMounted,
            mountPoint: mountPoint,
            verifiedViaProcMounts: verifiedViaProcMounts,
            hasMyDriveDirectory: hasMyDriveDirectory
        )
    }
}

/// Sub-stage emitted while bootstrapping a remote workload.
public enum ComputeWorkloadStage: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case installingWatchdog
    case pullingModel
    case startingServer
    case healthChecking
}

/// Throttled progress update emitted during remote workload bootstrap.
public struct ComputeWorkloadProgress: Sendable, Equatable, Hashable, Codable {
    public let stage: ComputeWorkloadStage
    public let fractionCompleted: Double
    public let downloadedGB: Double?
    public let totalGB: Double?

    public init(
        stage: ComputeWorkloadStage,
        fractionCompleted: Double,
        downloadedGB: Double? = nil,
        totalGB: Double? = nil
    ) {
        self.stage = stage
        self.fractionCompleted = fractionCompleted.isFinite ? min(1.0, max(0.0, fractionCompleted)) : 0.0
        if let downloaded = downloadedGB, downloaded.isFinite {
            self.downloadedGB = max(0.0, downloaded)
        } else {
            self.downloadedGB = nil
        }
        if let total = totalGB, total.isFinite, total > 0 {
            self.totalGB = total
        } else {
            self.totalGB = nil
        }
    }

    private enum CodingKeys: String, CodingKey {
        case stage
        case fractionCompleted
        case downloadedGB
        case totalGB
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let stage = try container.decode(ComputeWorkloadStage.self, forKey: .stage)
        let fractionCompleted = try container.decode(Double.self, forKey: .fractionCompleted)
        let downloadedGB = try container.decodeIfPresent(Double.self, forKey: .downloadedGB)
        let totalGB = try container.decodeIfPresent(Double.self, forKey: .totalGB)
        self.init(
            stage: stage,
            fractionCompleted: fractionCompleted,
            downloadedGB: downloadedGB,
            totalGB: totalGB
        )
    }
}

/// Active tunnel handle returned after local SSH forwarding (+ optional public link) comes up.
public struct ComputeTunnelHandle: Sendable, Equatable, Hashable, Codable {
    public let endpoint: String
    public let localPort: Int
    public let remotePort: Int
    public let localURL: URL
    public let publicURL: URL?
    public let publicExpiresAt: Date?
    public let tunnelPID: Int32

    public init(
        endpoint: String,
        localPort: Int,
        remotePort: Int,
        localURL: URL,
        publicURL: URL? = nil,
        publicExpiresAt: Date? = nil,
        tunnelPID: Int32
    ) {
        self.endpoint = endpoint
        self.localPort = localPort
        self.remotePort = remotePort
        self.localURL = localURL
        self.publicURL = publicURL
        self.publicExpiresAt = publicExpiresAt
        self.tunnelPID = tunnelPID
    }
}

/// Active public Cloudflare exposure handle.
public struct ComputePublicExposureHandle: Sendable, Equatable, Hashable, Codable {
    public let publicURL: URL
    public let expiresAt: Date
    public let hasQuickAccessKey: Bool

    public init(publicURL: URL, expiresAt: Date, hasQuickAccessKey: Bool) {
        self.publicURL = publicURL
        self.expiresAt = expiresAt
        self.hasQuickAccessKey = hasQuickAccessKey
    }
}

/// App-private secret kind persisted via `AtomicFileStore` (`0o600`, zero `SecItem*`).
public enum ComputeSecretKind: String, Sendable, Equatable, Hashable, Codable, CaseIterable, Identifiable {
    case huggingFace
    case cloudflareTunnel

    public var id: String { rawValue }
}

/// Redacted metadata for a stored app-private secret (never carries plaintext token).
public struct ComputeSecretMetadata: Sendable, Equatable, Hashable, Codable {
    public let kind: ComputeSecretKind
    public let isPresent: Bool
    public let maskedPreview: String?

    public init(kind: ComputeSecretKind, isPresent: Bool, maskedPreview: String?) {
        self.kind = kind
        self.isPresent = isPresent
        self.maskedPreview = isPresent ? maskedPreview : nil
    }

    private enum CodingKeys: String, CodingKey {
        case kind
        case isPresent
        case maskedPreview
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(ComputeSecretKind.self, forKey: .kind)
        let isPresent = try container.decode(Bool.self, forKey: .isPresent)
        let maskedPreview = try container.decodeIfPresent(String.self, forKey: .maskedPreview)
        self.init(kind: kind, isPresent: isPresent, maskedPreview: maskedPreview)
    }
}

/// Verified result of stopping a Colab runtime and confirming endpoint disappearance.
public struct ComputeStopVerificationResult: Sendable, Equatable, Hashable, Codable {
    public let endpoint: String
    public let verifiedStopped: Bool

    public init(endpoint: String, verifiedStopped: Bool) {
        self.endpoint = endpoint
        self.verifiedStopped = verifiedStopped
    }
}

/// Result of a single guarded `colab exec` kernel heartbeat ping.
public struct ComputeKernelHeartbeatResult: Sendable, Equatable, Hashable, Codable {
    public let endpoint: String
    public let timestamp: Date

    public init(endpoint: String, timestamp: Date = Date()) {
        self.endpoint = endpoint
        self.timestamp = timestamp
    }
}

/// Declarative request for incremental, fail-closed artifact pull over guarded SSH.
public struct ComputeArtifactSyncRequest: Sendable, Equatable, Hashable, Codable {
    public let accountID: String
    public let sessionName: String?
    public let endpoint: String
    public let remoteDirectory: String
    public let localDirectoryPath: String
    public let excludedDirectories: [String]
    public let maxFileBytes: Int64
    public let minFileAgeSeconds: Double
    public let timeoutSeconds: Int

    public init(
        accountID: String,
        sessionName: String?,
        endpoint: String,
        remoteDirectory: String,
        localDirectoryPath: String,
        excludedDirectories: [String],
        maxFileBytes: Int64 = 2_147_483_648,
        minFileAgeSeconds: Double = 2.0,
        timeoutSeconds: Int = 45
    ) {
        self.accountID = accountID
        self.sessionName = sessionName
        self.endpoint = endpoint
        self.remoteDirectory = remoteDirectory
        self.localDirectoryPath = localDirectoryPath
        self.excludedDirectories = excludedDirectories
        self.maxFileBytes = max(1, maxFileBytes)
        self.minFileAgeSeconds = max(0.0, minFileAgeSeconds)
        self.timeoutSeconds = min(max(timeoutSeconds, 5), 180)
    }
}

/// Summary of one incremental remote-to-local artifact sync pass.
public struct ComputeArtifactSyncResult: Sendable, Equatable, Hashable, Codable {
    public let remoteDirectory: String
    public let localDirectoryPath: String
    public let scannedFiles: Int
    public let downloadedFiles: Int
    public let skippedUpToDateFiles: Int
    public let skippedActiveFiles: Int
    public let skippedOversizeFiles: Int
    public let downloadedBytes: Int64
    public let remoteDirectoryMissing: Bool
    public let completedAt: Date

    public init(
        remoteDirectory: String,
        localDirectoryPath: String,
        scannedFiles: Int,
        downloadedFiles: Int,
        skippedUpToDateFiles: Int,
        skippedActiveFiles: Int = 0,
        skippedOversizeFiles: Int = 0,
        downloadedBytes: Int64,
        remoteDirectoryMissing: Bool = false,
        completedAt: Date = Date()
    ) {
        self.remoteDirectory = remoteDirectory
        self.localDirectoryPath = localDirectoryPath
        self.scannedFiles = max(0, scannedFiles)
        self.downloadedFiles = max(0, downloadedFiles)
        self.skippedUpToDateFiles = max(0, skippedUpToDateFiles)
        self.skippedActiveFiles = max(0, skippedActiveFiles)
        self.skippedOversizeFiles = max(0, skippedOversizeFiles)
        self.downloadedBytes = max(0, downloadedBytes)
        self.remoteDirectoryMissing = remoteDirectoryMissing
        self.completedAt = completedAt
    }
}

/// Model metadata retrieved from Hugging Face via proxy-enforced `URLSession`.
public struct ComputeHFModelMetadata: Sendable, Equatable, Hashable, Codable {
    public let repoID: String
    public let isGated: Bool
    public let weightsGBByQuant: [QuantizationPreset: Double]?
    public let kvCacheGB: Double?

    public init(
        repoID: String,
        isGated: Bool,
        weightsGBByQuant: [QuantizationPreset: Double]?,
        kvCacheGB: Double?
    ) {
        self.repoID = repoID
        self.isGated = isGated
        self.weightsGBByQuant = weightsGBByQuant
        self.kvCacheGB = kvCacheGB
    }
}

/// Lightweight Hugging Face GGUF model search item shared across Core, Infra, and App layers.
public struct ComputeHFModelSearchItem: Equatable, Hashable, Sendable, Identifiable, Codable {
    public var id: String { repoID }
    public let repoID: String
    public let downloads: Int
    public let likes: Int
    public let isGated: Bool

    public init(
        repoID: String,
        downloads: Int = 0,
        likes: Int = 0,
        isGated: Bool = false
    ) {
        self.repoID = repoID.trimmingCharacters(in: .whitespacesAndNewlines)
        self.downloads = max(0, downloads)
        self.likes = max(0, likes)
        self.isGated = isGated
    }

    private enum CodingKeys: String, CodingKey {
        case repoID
        case downloads
        case likes
        case isGated
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let repoID = try container.decode(String.self, forKey: .repoID)
        let downloads = try container.decodeIfPresent(Int.self, forKey: .downloads) ?? 0
        let likes = try container.decodeIfPresent(Int.self, forKey: .likes) ?? 0
        let isGated = try container.decodeIfPresent(Bool.self, forKey: .isGated) ?? false
        self.init(repoID: repoID, downloads: downloads, likes: likes, isGated: isGated)
    }
}

/// Structured cross-layer error boundary emitted by `ComputeBackendService` implementations.
public enum ComputeBackendError: Error, Sendable, Equatable, Hashable {
    case keyringUnavailable
    case activeAccountNotAdopted
    case legacyTokenFileConflict
    case oauthAuthorizationRequired
    case oauthTimedOut
    case oauthRejected
    case allocationRefused412
    case acceleratorRejected400
    case allocationCapacity503
    case sessionLost404
    case sshConcurrencyLimit429
    case localPortInUse(Int)
    case proxyGuardBlockedAssign
    case socks5MissingPySocks
    case proxyOffline
    case driveMountUnverified
    case stopUnverified(endpoint: String)
    case toolchainMissing
    case cancelled
    case backendFailure(code: String)
}

/// Cross-layer async backend boundary implemented by `HimalayaInfra` (Phase 2B)
/// and injected as a mock in `HimalayaFeatures` tests and GUI smoke runs.
public protocol ComputeBackendService: Sendable {
    // Accounts & OAuth
    func listAccounts() async throws -> [ComputeAccountSummary]
    /// Adopts an existing unmanaged native `google-colab-cli` keyring credential into an isolated Himalaya slot.
    func adoptActiveKeyringAccount() async throws -> ComputeAccountSummary?
    func beginAccountAuthorization(reauthorizingAccountID: String?) async throws -> ComputeOAuthBeginResult
    func completeAccountAuthorization(
        authorizationCode: String,
        reauthorizingAccountID: String?
    ) async throws -> ComputeAccountSummary
    func cancelAccountAuthorization() async
    func switchActiveAccount(accountID: String) async throws
    func removeAccount(accountID: String) async throws

    // Usage & Remote Sessions
    func fetchUsage(accountID: String) async throws -> ComputeUsageSnapshot
    func listServerSessions(accountID: String) async throws -> [ColabServerSession]

    // Runtime Allocation, External Adoption & Verified Teardown
    func allocateSession(request: ComputeAllocationRequest) async throws -> ComputeAllocationResult
    /// Synthesizes a local managed binding in the account's isolated `colab-state.json` for taking over an external/unnamed `[?]` endpoint.
    func adoptExternalSession(accountID: String, endpoint: String) async throws -> String
    /// Removes ONLY the local synthetic binding created during external takeover without issuing remote `unassign`.
    func releaseAdoptedExternalBinding(accountID: String, endpoint: String) async
    func stopAndVerifySession(
        accountID: String,
        endpoint: String,
        sessionName: String?,
        saveToDrive: Bool
    ) async throws -> ComputeStopVerificationResult

    // Google Drive Consent & Verification
    func requestDriveMount(accountID: String, sessionName: String) async throws -> ComputeDriveMountChallenge
    func confirmDriveMountAndVerify(accountID: String, sessionName: String) async throws -> ComputeDriveMountResult
    /// Cancels and cleans up any pending background Drive mount helper for `(accountID, sessionName)`.
    func cancelPendingDriveMount(accountID: String, sessionName: String) async

    // Remote Workload Bootstrap & Watchdog
    func bootstrapWorkload(
        accountID: String,
        sessionName: String,
        config: ComputeDraftConfig,
        onProgress: @Sendable (ComputeWorkloadProgress) -> Void
    ) async throws
    func extendWatchdogDeadline(
        accountID: String,
        sessionName: String,
        additionalSeconds: Int
    ) async throws
    /// Sends a lightweight guarded `colab exec` kernel heartbeat without touching `/tmp/himalaya-watchdog.heartbeat`.
    func sendKernelHeartbeat(
        accountID: String,
        sessionName: String,
        endpoint: String
    ) async throws -> ComputeKernelHeartbeatResult
    /// Pulls new or modified remote artifacts incrementally over guarded SSH with atomic local writes.
    func syncRemoteArtifacts(
        request: ComputeArtifactSyncRequest
    ) async throws -> ComputeArtifactSyncResult

    // Local SSH Forwarding & Optional Public Exposure
    func openLocalTunnel(
        accountID: String,
        sessionName: String?,
        endpoint: String,
        localPort: Int,
        remotePort: Int
    ) async throws -> ComputeTunnelHandle
    func closeLocalTunnel(endpoint: String) async
    func isLocalTunnelAlive(endpoint: String) async -> Bool
    func openCloudflareExposure(
        accountID: String,
        sessionName: String,
        remotePort: Int,
        exposureMinutes: Int
    ) async throws -> ComputePublicExposureHandle
    func closeCloudflareExposure(accountID: String, sessionName: String) async

    /// Terminates ONLY local SSH tunnels and local auxiliary subprocesses (Drive/OAuth helpers).
    /// NEVER stops remote billable Colab VMs.
    func shutdownLocalSubprocessesOnly() async

    // App-Private Secrets & Local SSH Keys
    func loadSecretMetadata() async throws -> [ComputeSecretMetadata]
    func saveSecret(kind: ComputeSecretKind, value: String) async throws -> ComputeSecretMetadata
    func removeSecret(kind: ComputeSecretKind) async throws
    func ensureEd25519SSHKey(regenerate: Bool) async throws -> ComputeSSHKeyStatus

    // Hugging Face Metadata, Live GGUF Search & Toolchain Self-Checks
    func fetchHFModelMetadata(repoID: String) async throws -> ComputeHFModelMetadata
    func searchHFModels(query: String, limit: Int) async throws -> [ComputeHFModelSearchItem]
    func inspectToolchain(requiresPySocks: Bool) async throws -> ComputeToolchainReport
    func runCheckItem(
        _ item: ComputeCheckItemID,
        accountID: String?,
        requiresPySocks: Bool
    ) async -> ComputeCheckStatus
}

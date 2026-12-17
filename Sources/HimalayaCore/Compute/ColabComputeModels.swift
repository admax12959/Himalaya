public import Foundation
import Darwin

// MARK: - Internal Helpers

private func nonEmptyTrimmed(_ raw: String?) -> String? {
    guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
    return trimmed
}

private func nonNegativeFinite(_ value: Double) -> Double {
    value.isFinite ? max(0.0, value) : 0.0
}

private extension KeyedDecodingContainer {
    func opt<T: Decodable>(_ key: Key, _ fallback: T) throws -> T {
        try decodeIfPresent(T.self, forKey: key) ?? fallback
    }
}

// MARK: - Compute Recipes & Accelerators

public enum ComputeRecipe: String, Sendable, Equatable, Hashable, Codable, CaseIterable, Identifiable {
    case llm, comfyui, notebook
    public var id: String { rawValue }
    public var defaultAccelerator: ColabAccelerator { switch self { case .llm: .a100; case .comfyui: .a100; case .notebook: .t4 } }
    public var defaultRequire80GB: Bool { self == .llm }
    public var defaultModelID: String { switch self { case .llm: "qwen3-32b"; case .comfyui: "flux-dev"; case .notebook: "nb-blank" } }
    public var defaultLocalPort: Int { switch self { case .llm: 8000; case .comfyui: 8188; case .notebook: 8888 } }
    public var defaultEndpointPath: String { switch self { case .llm: "/v1"; case .comfyui: ""; case .notebook: "/lab" } }
    public var defaultMountDrive: Bool { switch self { case .llm: false; case .comfyui: true; case .notebook: true } }
    public var supportsModelHotSwap: Bool { self != .notebook }
}

public enum ColabAccelerator: String, Sendable, Equatable, Hashable, Codable, CaseIterable, Identifiable {
    case t4, l4, a100, h100, g4
    public var id: String { rawValue }
    public var cliFlagValue: String { switch self { case .t4: "T4"; case .l4: "L4"; case .a100: "A100"; case .h100: "H100"; case .g4: "G4" } }
    /// Marketing / display VRAM capacity in decimal GB (e.g. 16 GB T4, 24 GB L4, 80 GB A100).
    public var nominalVRAMGB: Double { switch self { case .t4: 16.0; case .l4: 24.0; case .a100: 80.0; case .h100: 80.0; case .g4: 96.0 } }
    /// Conservative marketing VRAM capacity when A100 80GB strict filter is not locked.
    public var conservativeWorstCaseVRAMGB: Double { self == .a100 ? 40.0 : nominalVRAMGB }
    /// Real Colab-measured usable GPU VRAM in binary GiB (accounts for ECC/driver reservation and decimal GB vs binary GiB).
    public var usableVRAMGiB: Double {
        switch self {
        case .t4: 15.0
        case .l4: 22.5
        case .a100: 79.3
        case .h100: 79.5
        case .g4: 95.0
        }
    }
    /// Conservative usable VRAM in GiB when A100 80GB strict filter is not locked (40GB A100 yields ~39.5 GiB usable).
    public var conservativeUsableVRAMGiB: Double { self == .a100 ? 39.5 : usableVRAMGiB }
    /// Calibrated Colab static CU/hour burn rates (A100 80GB: 13.10, G4: 11.20).
    public var estimatedCUPerHour: Double { switch self { case .t4: 1.9; case .l4: 4.8; case .a100: 13.10; case .h100: 18.5; case .g4: 11.20 } }
    public var supportsHighMem: Bool { self == .t4 || self == .a100 }
    public var supports80GBStrictFilter: Bool { self == .a100 }
    public func effectiveHighMemFlag(requested: Bool) -> Bool { requested && supportsHighMem }

    public static func parseCLIHardware(_ raw: String) -> ColabAccelerator? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() {
        case "T4": .t4; case "L4": .l4; case "A100": .a100; case "H100": .h100; case "G4": .g4; default: nil
        }
    }
}

public enum QuantizationPreset: String, Sendable, Equatable, Hashable, Codable, CaseIterable, Identifiable {
    case auto, q8_0 = "Q8_0", q6_K = "Q6_K", q4_K_M = "Q4_K_M"
    public var id: String { rawValue }
    public static let concretePresets: [QuantizationPreset] = [.q8_0, .q6_K, .q4_K_M]
    public var isConcrete: Bool { self != .auto }
}

// MARK: - Canonical Hugging Face Repo ID

/// Single-source Hugging Face repository identifier normalizer shared across Core, Infra, and App.
/// Strips URL prefixes (`https://huggingface.co/`, `https://hf.co/`), `/tree/...`, `/blob/...`,
/// `/resolve/...`, query/fragment suffixes, `.git`, and `:quant` hints, while validating `owner/repo`.
public struct CanonicalHFRepoID: Sendable, Equatable, Hashable, Codable, CustomStringConvertible {
    public let value: String
    /// Case-insensitive canonical key (`value.lowercased()`) for cache and deduplication lookups.
    public let normalizedKey: String

    public var owner: String { String(value.split(separator: "/", maxSplits: 1)[0]) }
    public var repoName: String { String(value.split(separator: "/", maxSplits: 1)[1]) }
    public var description: String { value }

    private static let allowedScalarSet = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-")
    private static let urlPrefixes: [String] = [
        "https://huggingface.co/",
        "http://huggingface.co/",
        "https://www.huggingface.co/",
        "http://www.huggingface.co/",
        "huggingface.co/",
        "www.huggingface.co/",
        "https://hf.co/",
        "http://hf.co/",
        "hf.co/"
    ]

    public init?(_ raw: String) {
        var working = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !working.isEmpty else { return nil }

        let lowered = working.lowercased()
        for prefix in Self.urlPrefixes where lowered.hasPrefix(prefix) {
            working = String(working.dropFirst(prefix.count))
            break
        }

        // Strip query string and URL fragment if present.
        if let qIdx = working.firstIndex(of: "?") { working = String(working[..<qIdx]) }
        if let fIdx = working.firstIndex(of: "#") { working = String(working[..<fIdx]) }
        working = working.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !working.isEmpty, !working.contains(where: \.isWhitespace) else { return nil }

        let rawParts = working.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard rawParts.count >= 2 else { return nil }
        let owner = rawParts[0]
        var repo = rawParts[1]

        // Only allow extra path segments when they belong to known HF web URL subpaths (tree/blob/resolve/raw/commits/discussions).
        if rawParts.count > 2 {
            let sub = rawParts[2].lowercased()
            let knownSubpaths: Set<String> = ["tree", "blob", "resolve", "raw", "commits", "discussions", "settings", "files"]
            guard knownSubpaths.contains(sub) else { return nil }
        }

        // Strip `:quant` suffix (e.g. `Qwen/Qwen3-32B-GGUF:Q4_K_M`) and trailing `.git`.
        if let colon = repo.firstIndex(of: ":") {
            repo = String(repo[..<colon])
        }
        if repo.lowercased().hasSuffix(".git") {
            repo = String(repo.dropLast(4))
        }

        guard Self.isValidSegment(owner), Self.isValidSegment(repo) else { return nil }
        self.value = "\(owner)/\(repo)"
        self.normalizedKey = self.value.lowercased()
    }

    private static func isValidSegment(_ segment: String) -> Bool {
        guard !segment.isEmpty, segment != ".", segment != "..", !segment.contains("..") else { return false }
        return segment.unicodeScalars.allSatisfy { allowedScalarSet.contains($0) }
    }

    public static func normalize(_ raw: String) -> String? {
        CanonicalHFRepoID(raw)?.value
    }

    public static func cacheKey(_ raw: String) -> String? {
        CanonicalHFRepoID(raw)?.normalizedKey
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        guard let parsed = CanonicalHFRepoID(raw) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid Hugging Face repository ID: \(raw)")
        }
        self = parsed
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(value)
    }
}

// MARK: - Model Specs & Catalog

public struct ComputeModelSpec: Sendable, Equatable, Hashable, Codable, Identifiable {
    public let id: String, recipe: ComputeRecipe, displayName: String, hfRepoID: String?
    public let requiresHFToken: Bool, weightsGBByQuant: [QuantizationPreset: Double]?, kvCacheGB: Double?
    public let hasGGUFFiles: Bool?, kvBytesPerToken: Double?, maxContextTokens: Int?
    public let autoWeightCandidatesGB: [Double]?, mmprojWeightGB: Double?

    public init(
        id: String,
        recipe: ComputeRecipe,
        displayName: String,
        hfRepoID: String? = nil,
        requiresHFToken: Bool = false,
        weightsGBByQuant: [QuantizationPreset: Double]?,
        kvCacheGB: Double?,
        hasGGUFFiles: Bool? = nil,
        kvBytesPerToken: Double? = nil,
        maxContextTokens: Int? = nil,
        autoWeightCandidatesGB: [Double]? = nil,
        mmprojWeightGB: Double? = nil
    ) {
        self.id = id; self.recipe = recipe; self.displayName = displayName; self.hfRepoID = hfRepoID
        self.requiresHFToken = requiresHFToken; self.weightsGBByQuant = weightsGBByQuant; self.kvCacheGB = kvCacheGB
        self.hasGGUFFiles = hasGGUFFiles
        self.kvBytesPerToken = kvBytesPerToken
        self.maxContextTokens = maxContextTokens.flatMap { $0 > 0 ? $0 : nil }
        if let rawCands = autoWeightCandidatesGB {
            let valid = rawCands.filter { $0.isFinite && $0 > 0 }
            self.autoWeightCandidatesGB = valid.isEmpty ? nil : valid
        } else {
            self.autoWeightCandidatesGB = nil
        }
        self.mmprojWeightGB = mmprojWeightGB.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil }
    }

    private enum CodingKeys: String, CodingKey {
        case id, recipe, displayName, hfRepoID, requiresHFToken, weightsGBByQuant, kvCacheGB
        case hasGGUFFiles, kvBytesPerToken, maxContextTokens, autoWeightCandidatesGB, mmprojWeightGB
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try c.decode(String.self, forKey: .id),
            recipe: try c.decode(ComputeRecipe.self, forKey: .recipe),
            displayName: try c.decode(String.self, forKey: .displayName),
            hfRepoID: try c.decodeIfPresent(String.self, forKey: .hfRepoID),
            requiresHFToken: try c.opt(.requiresHFToken, false),
            weightsGBByQuant: try c.decodeIfPresent([QuantizationPreset: Double].self, forKey: .weightsGBByQuant),
            kvCacheGB: try c.decodeIfPresent(Double.self, forKey: .kvCacheGB),
            hasGGUFFiles: try c.decodeIfPresent(Bool.self, forKey: .hasGGUFFiles),
            kvBytesPerToken: try c.decodeIfPresent(Double.self, forKey: .kvBytesPerToken),
            maxContextTokens: try c.decodeIfPresent(Int.self, forKey: .maxContextTokens),
            autoWeightCandidatesGB: try c.decodeIfPresent([Double].self, forKey: .autoWeightCandidatesGB),
            mmprojWeightGB: try c.decodeIfPresent(Double.self, forKey: .mmprojWeightGB)
        )
    }

    /// Convenience adapter converting fetched `ComputeHFModelMetadata` into a `ComputeModelSpec`.
    public static func fromHFMetadata(
        _ metadata: ComputeHFModelMetadata,
        recipe: ComputeRecipe,
        displayName: String? = nil
    ) -> ComputeModelSpec {
        let canonical = CanonicalHFRepoID.normalize(metadata.repoID) ?? metadata.repoID.trimmingCharacters(in: .whitespacesAndNewlines)
        return ComputeModelSpec(
            id: canonical,
            recipe: recipe,
            displayName: nonEmptyTrimmed(displayName) ?? ComputeCustomModelEntry.defaultDisplayName(for: canonical),
            hfRepoID: canonical,
            requiresHFToken: metadata.isGated,
            weightsGBByQuant: metadata.weightsGBByQuant,
            kvCacheGB: metadata.kvCacheGB,
            hasGGUFFiles: metadata.hasGGUFFiles,
            kvBytesPerToken: metadata.kvBytesPerToken,
            maxContextTokens: metadata.maxContextTokens,
            autoWeightCandidatesGB: metadata.autoWeightCandidatesGB,
            mmprojWeightGB: metadata.mmprojWeightGB
        )
    }

    private var hasValidOptionalKVFields: Bool {
        if let kv = kvCacheGB, (!kv.isFinite || kv < 0) { return false }
        if let bpt = kvBytesPerToken, (!bpt.isFinite || bpt <= 0) { return false }
        if let mm = mmprojWeightGB, (!mm.isFinite || mm < 0) { return false }
        return true
    }

    public var isIncompatibleLLMFormat: Bool {
        recipe == .llm && hasGGUFFiles == false
    }

    public var hasCompleteVRAMMetadata: Bool {
        guard !isIncompatibleLLMFormat, hasValidOptionalKVFields, let weights = weightsGBByQuant else { return false }
        return QuantizationPreset.concretePresets.allSatisfy { weights[$0].map { $0.isFinite && $0 > 0 } ?? false }
    }

    public func hasVRAMMetadata(for quantization: QuantizationPreset) -> Bool {
        guard !isIncompatibleLLMFormat, hasValidOptionalKVFields else { return false }
        if quantization.isConcrete {
            return weightsGBByQuant?[quantization].map { $0.isFinite && $0 > 0 } ?? false
        }
        if let cands = autoWeightCandidatesGB, cands.contains(where: { $0.isFinite && $0 > 0 }) { return true }
        guard let weights = weightsGBByQuant else { return false }
        return QuantizationPreset.concretePresets.contains { weights[$0].map { $0.isFinite && $0 > 0 } ?? false }
    }
}

public enum ComputeModelCatalog {
    public static let builtInModels: [ComputeModelSpec] = [
        .init(id: "qwen3-32b", recipe: .llm, displayName: "Qwen3-32B", hfRepoID: "Qwen/Qwen3-32B-GGUF", weightsGBByQuant: [.q8_0: 36.0, .q6_K: 28.0, .q4_K_M: 21.0], kvCacheGB: 8.0, hasGGUFFiles: true),
        .init(id: "qwen25-14b", recipe: .llm, displayName: "Qwen2.5-14B", hfRepoID: "Qwen/Qwen2.5-14B-Instruct-GGUF", weightsGBByQuant: [.q8_0: 16.0, .q6_K: 13.0, .q4_K_M: 9.5], kvCacheGB: 4.0, hasGGUFFiles: true),
        .init(id: "qwen25-7b", recipe: .llm, displayName: "Qwen2.5-7B", hfRepoID: "Qwen/Qwen2.5-7B-Instruct-GGUF", weightsGBByQuant: [.q8_0: 9.0, .q6_K: 7.0, .q4_K_M: 5.5], kvCacheGB: 3.0, hasGGUFFiles: true),
        .init(id: "llama31-8b", recipe: .llm, displayName: "Llama 3.1 8B", hfRepoID: "meta-llama/Llama-3.1-8B-Instruct", requiresHFToken: true, weightsGBByQuant: [.q8_0: 9.0, .q6_K: 7.0, .q4_K_M: 5.5], kvCacheGB: 3.0, hasGGUFFiles: true),
        .init(id: "qwen3-14b", recipe: .llm, displayName: "Qwen3-14B", hfRepoID: "Qwen/Qwen3-14B-GGUF", weightsGBByQuant: [.q8_0: 16.0, .q6_K: 12.5, .q4_K_M: 9.2], kvCacheGB: 4.0, hasGGUFFiles: true),
        .init(id: "deepseek-r1-qwen-32b", recipe: .llm, displayName: "DeepSeek-R1-Qwen-32B", hfRepoID: "unsloth/DeepSeek-R1-Distill-Qwen-32B-GGUF", weightsGBByQuant: [.q8_0: 35.0, .q6_K: 27.0, .q4_K_M: 20.0], kvCacheGB: 6.0, hasGGUFFiles: true),
        .init(id: "qwen25-coder-32b", recipe: .llm, displayName: "Qwen2.5-Coder-32B", hfRepoID: "Qwen/Qwen2.5-Coder-32B-Instruct-GGUF", weightsGBByQuant: [.q8_0: 35.0, .q6_K: 27.0, .q4_K_M: 20.0], kvCacheGB: 6.0, hasGGUFFiles: true),
        // Real FLUX.1 BF16 checkpoint weights (~23.8 GB = 22.2 GiB); ComfyUI does not have a fabricated 7.0 GB Q4_K_M tier.
        .init(id: "flux-dev", recipe: .comfyui, displayName: "FLUX.1-dev", hfRepoID: "black-forest-labs/FLUX.1-dev", requiresHFToken: true, weightsGBByQuant: [.q8_0: 22.2, .q6_K: 22.2, .q4_K_M: 22.2], kvCacheGB: 6.0),
        .init(id: "flux-schnell", recipe: .comfyui, displayName: "FLUX.1-schnell", hfRepoID: "black-forest-labs/FLUX.1-schnell", weightsGBByQuant: [.q8_0: 22.2, .q6_K: 22.2, .q4_K_M: 22.2], kvCacheGB: 5.5),
        .init(id: "sdxl", recipe: .comfyui, displayName: "SDXL 1.0", hfRepoID: "stabilityai/stable-diffusion-xl-base-1.0", weightsGBByQuant: [.q8_0: 7.0, .q6_K: 7.0, .q4_K_M: 7.0], kvCacheGB: 2.0),
        .init(id: "nb-blank", recipe: .notebook, displayName: "Blank Notebook", weightsGBByQuant: [.q8_0: 1.5, .q6_K: 1.5, .q4_K_M: 1.5], kvCacheGB: 0.5),
        .init(id: "nb-torch", recipe: .notebook, displayName: "PyTorch 2.6", weightsGBByQuant: [.q8_0: 4.0, .q6_K: 4.0, .q4_K_M: 4.0], kvCacheGB: 2.0),
        .init(id: "nb-vllm", recipe: .notebook, displayName: "vLLM Dev", weightsGBByQuant: [.q8_0: 6.5, .q6_K: 6.5, .q4_K_M: 6.5], kvCacheGB: 2.5)
    ]

    public static func model(id: String) -> ComputeModelSpec? { builtInModels.first { $0.id == id } }
    public static func models(for recipe: ComputeRecipe) -> [ComputeModelSpec] { builtInModels.filter { $0.recipe == recipe } }
}

public struct ComputeCustomModelEntry: Sendable, Equatable, Hashable, Codable, Identifiable {
    public let recipe: ComputeRecipe, repoID: String, addedAt: Date
    public var displayName: String
    public var id: String { "\(recipe.rawValue):\(repoID)" }

    public static func normalizedRepoID(_ raw: String) -> String? {
        CanonicalHFRepoID.normalize(raw)
    }

    public static func defaultDisplayName(for repoID: String) -> String {
        let trimmed = repoID.trimmingCharacters(in: .whitespacesAndNewlines)
        if let slash = trimmed.lastIndex(of: "/"), let suffix = nonEmptyTrimmed(String(trimmed[trimmed.index(after: slash)...])) { return suffix }
        return trimmed
    }

    public init?(recipe: ComputeRecipe, repoID: String, displayName: String? = nil, addedAt: Date = Date()) {
        guard recipe != .notebook, let normalized = Self.normalizedRepoID(repoID) else { return nil }
        self.recipe = recipe; self.repoID = normalized; self.addedAt = addedAt
        self.displayName = nonEmptyTrimmed(displayName) ?? Self.defaultDisplayName(for: normalized)
    }

    private enum CodingKeys: String, CodingKey { case recipe, repoID, displayName, addedAt }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard let validated = Self(
            recipe: try c.decode(ComputeRecipe.self, forKey: .recipe),
            repoID: try c.decode(String.self, forKey: .repoID),
            displayName: try c.decodeIfPresent(String.self, forKey: .displayName),
            addedAt: try c.opt(.addedAt, Date())
        ) else {
            throw DecodingError.dataCorruptedError(forKey: .repoID, in: c, debugDescription: "Invalid custom model entry")
        }
        self = validated
    }
}

public enum ComputeModelFavoriteKey {
    public static func builtIn(_ modelID: String) -> String { "builtin:\(modelID.trimmingCharacters(in: .whitespacesAndNewlines))" }
    public static func custom(recipe: ComputeRecipe, repoID: String) -> String { "custom:\(recipe.rawValue):\(repoID.trimmingCharacters(in: .whitespacesAndNewlines))" }
}

// MARK: - Sniper Cadence, Window Schedule, Candidates & Telemetry

public enum SniperCadence: String, Sendable, Equatable, Hashable, Codable, CaseIterable, Identifiable {
    case balanced, steady, conservative
    public static let minimumJitteredSeconds: Int = 15
    public static let jitterRatio: Double = 0.25
    public var id: String { rawValue }
    public var baseSeconds: Int { switch self { case .balanced: 30; case .steady: 60; case .conservative: 120 } }

    public static func jitteredDelaySeconds(baseSeconds: Int, unitRandom: Double) -> Int {
        let r = unitRandom.isFinite ? min(1.0, max(0.0, unitRandom)) : 0.5
        return max(Self.minimumJitteredSeconds, Int((Double(baseSeconds) * ((1.0 - Self.jitterRatio) + 2.0 * Self.jitterRatio * r)).rounded()))
    }

    public func jitteredDelaySeconds(unitRandom: Double) -> Int {
        Self.jitteredDelaySeconds(baseSeconds: baseSeconds, unitRandom: unitRandom)
    }
}

public enum SniperRecurrence: String, Sendable, Equatable, Hashable, Codable, CaseIterable, Identifiable {
    case once, daily
    public var id: String { rawValue }
}

public struct SniperWindowSchedule: Sendable, Equatable, Hashable, Codable {
    public static let minimumWindowMinutes: Int = 15
    public static let minutesPerDay: Int = 1_440
    public let startMinute: Int, endMinute: Int, recurrence: SniperRecurrence

    public var crossesMidnight: Bool { endMinute < startMinute }
    public var durationMinutes: Int { endMinute > startMinute ? (endMinute - startMinute) : ((Self.minutesPerDay - startMinute) + endMinute) }

    public init?(startMinute: Int, endMinute: Int, recurrence: SniperRecurrence = .once) {
        guard (0..<Self.minutesPerDay).contains(startMinute), (0..<Self.minutesPerDay).contains(endMinute), startMinute != endMinute else { return nil }
        let duration = endMinute > startMinute ? (endMinute - startMinute) : ((Self.minutesPerDay - startMinute) + endMinute)
        guard duration >= Self.minimumWindowMinutes else { return nil }
        self.startMinute = startMinute; self.endMinute = endMinute; self.recurrence = recurrence
    }

    private enum CodingKeys: String, CodingKey { case startMinute, endMinute, recurrence }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard let validated = Self(
            startMinute: try c.decode(Int.self, forKey: .startMinute),
            endMinute: try c.decode(Int.self, forKey: .endMinute),
            recurrence: try c.opt(.recurrence, .once)
        ) else {
            throw DecodingError.dataCorruptedError(forKey: .endMinute, in: c, debugDescription: "Invalid SniperWindowSchedule range or duration (<15m)")
        }
        self = validated
    }
}

public struct SniperWindowInterval: Sendable, Equatable, Hashable, Codable {
    public let start: Date, end: Date
    public init(start: Date, end: Date) { self.start = start; self.end = end }
    public func contains(_ date: Date) -> Bool { date >= start && date < end }
}

/// Pure DST-safe and midnight-wrap-safe calendar arithmetic for `SniperWindowSchedule` (CE #15 hardened).
public enum SniperWindowMath {
    private static func resolveMinuteOfDay(onDayStart dayStart: Date, minuteOfDay: Int, repeatedTimePolicy: Calendar.RepeatedTimePolicy, calendar: Calendar) -> (date: Date, wasShifted: Bool)? {
        let h = minuteOfDay / 60, m = minuteOfDay % 60
        guard let resolved = calendar.date(bySettingHour: h, minute: m, second: 0, of: dayStart, matchingPolicy: .nextTime, repeatedTimePolicy: repeatedTimePolicy, direction: .forward) else { return nil }
        let comps = calendar.dateComponents([.hour, .minute], from: resolved)
        return (resolved, comps.hour != h || comps.minute != m)
    }

    private static func intervalsAnchoredAt(startDay: Date, schedule: SniperWindowSchedule, calendar: Calendar) -> [SniperWindowInterval] {
        guard let endDay = schedule.crossesMidnight ? calendar.date(byAdding: .day, value: 1, to: startDay) : startDay else { return [] }
        // CE #15: `.daily` emits ONE occurrence per local calendar day (`.first`); `.once` preserves `.last` support.
        let policies: [Calendar.RepeatedTimePolicy] = schedule.recurrence == .daily ? [.first] : [.first, .last]
        let intendedSeconds = TimeInterval(schedule.durationMinutes * 60)
        let minSeconds = TimeInterval(SniperWindowSchedule.minimumWindowMinutes * 60)

        var results: [SniperWindowInterval] = []
        for policy in policies {
            guard let startRes = resolveMinuteOfDay(onDayStart: startDay, minuteOfDay: schedule.startMinute, repeatedTimePolicy: policy, calendar: calendar),
                  let endRes = resolveMinuteOfDay(onDayStart: endDay, minuteOfDay: schedule.endMinute, repeatedTimePolicy: policy, calendar: calendar)
            else { continue }
            let start = startRes.date
            var end = endRes.date
            // CE #15 (spring-forward): preserve scheduled intended duration if start/end fell in a DST gap.
            if startRes.wasShifted || endRes.wasShifted || end <= start || end.timeIntervalSince(start) < minSeconds {
                end = max(end, start.addingTimeInterval(intendedSeconds))
            }
            guard end > start else { continue }
            let interval = SniperWindowInterval(start: start, end: end)
            if !results.contains(interval) { results.append(interval) }
        }
        return results
    }

    private static func sortedCandidateIntervals(for schedule: SniperWindowSchedule, around anchorDate: Date, dayRange: ClosedRange<Int>, calendar: Calendar) -> [SniperWindowInterval] {
        let anchorDay = calendar.startOfDay(for: anchorDate)
        var all: [SniperWindowInterval] = []
        for offset in dayRange {
            guard let anchor = calendar.date(byAdding: .day, value: offset, to: anchorDay) else { continue }
            for interval in intervalsAnchoredAt(startDay: anchor, schedule: schedule, calendar: calendar) where !all.contains(interval) {
                all.append(interval)
            }
        }
        return all.sorted { $0.start != $1.start ? $0.start < $1.start : $0.end < $1.end }
    }

    public static func resolveWindow(for schedule: SniperWindowSchedule, at now: Date, calendar: Calendar = .current) -> (active: SniperWindowInterval?, next: SniperWindowInterval?) {
        let candidates = sortedCandidateIntervals(for: schedule, around: now, dayRange: -1...2, calendar: calendar)
        let active = candidates.first { $0.contains(now) }
        let nextAnchor = active?.end ?? now
        return (active, candidates.first { $0.start >= nextAnchor && $0.start > now })
    }

    public static func nextWindow(for schedule: SniperWindowSchedule, after date: Date, calendar: Calendar = .current) -> SniperWindowInterval? {
        sortedCandidateIntervals(for: schedule, around: date, dayRange: -1...3, calendar: calendar).first { $0.start > date }
    }
}

public struct SniperCandidate: Sendable, Equatable, Hashable, Codable {
    public let accelerator: ColabAccelerator, requestHighMem: Bool, require80GB: Bool

    public init(accelerator: ColabAccelerator, requestHighMem: Bool = false, require80GB: Bool = false) {
        self.accelerator = accelerator
        self.requestHighMem = accelerator.effectiveHighMemFlag(requested: requestHighMem)
        self.require80GB = accelerator.supports80GBStrictFilter && require80GB
    }

    public static func buildCompatibleLadder(from config: ComputeDraftConfig, model: ComputeModelSpec?, allowFallbackTiers: Bool, allowRelaxHighMem: Bool) -> [SniperCandidate] {
        let primary = SniperCandidate(accelerator: config.accelerator, requestHighMem: config.requestHighMem, require80GB: config.effectiveRequire80GB)
        var ladder = [primary]
        func add(_ c: SniperCandidate) { if !ladder.contains(c) { ladder.append(c) } }

        if allowRelaxHighMem && primary.requestHighMem {
            add(SniperCandidate(accelerator: primary.accelerator, requestHighMem: false, require80GB: primary.require80GB))
        }
        guard allowFallbackTiers else { return ladder }

        let tiers: [ColabAccelerator] = [.h100, .a100, .g4, .l4, .t4]
        let startRank = tiers.firstIndex(of: config.accelerator) ?? 0
        let primaryCap = (config.accelerator == .a100 && !config.effectiveRequire80GB) ? config.accelerator.conservativeUsableVRAMGiB : config.accelerator.usableVRAMGiB
        let matchingModel = model.flatMap { $0.recipe == config.recipe ? $0 : nil }

        func fits(_ c: SniperCandidate) -> Bool {
            var probe = config
            probe.accelerator = c.accelerator; probe.requestHighMem = c.requestHighMem; probe.require80GB = c.require80GB
            switch ComputeVRAMEstimator.estimate(config: probe, model: matchingModel) {
            case .estimated(let b): return b.fits
            case .unknown: return c.accelerator.conservativeUsableVRAMGiB >= primaryCap
            case .incompatibleFormat: return false
            }
        }

        if config.accelerator == .a100 && config.effectiveRequire80GB {
            let unlocked = SniperCandidate(accelerator: .a100, requestHighMem: false, require80GB: false)
            if fits(unlocked) { add(unlocked) }
        }
        for tier in tiers.dropFirst(startRank + 1) {
            let cand = SniperCandidate(accelerator: tier, requestHighMem: false, require80GB: false)
            if fits(cand) { add(cand) }
            else if tier.supports80GBStrictFilter {
                let strict80 = SniperCandidate(accelerator: tier, requestHighMem: false, require80GB: true)
                if fits(strict80) { add(strict80) }
            }
        }
        return ladder
    }
}

public enum SniperHardBlockReason: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case oauthAuthorizationRequired, quotaExceeded403, denylisted403
    case rateLimit429CircuitBroken, precondition412Exhausted, capacity503CircuitBroken, acceleratorQuotaUnavailable
    case proxyUnavailable, balanceBelowFloor, launchGateBlocked
}

public struct SniperScheduleConfig: Sendable, Equatable, Hashable, Codable {
    public static let minWindowAttempts: Int = 1
    public static let defaultWindowAttempts: Int = 180
    public static let maxWindowAttemptsLimit: Int = 360

    public var enabled: Bool, schedule: SniperWindowSchedule, cadence: SniperCadence
    public var allowFallbackTiers: Bool, allowRelaxHighMem: Bool, keepMacAwakeInWindow: Bool, extendIdleGuardOnGrab: Bool
    public var maxWindowAttempts: Int { didSet { maxWindowAttempts = Self.clampWindowAttempts(maxWindowAttempts) } }

    public init(
        enabled: Bool = false,
        schedule: SniperWindowSchedule = SniperWindowSchedule(startMinute: 60, endMinute: 360, recurrence: .once)!,
        cadence: SniperCadence = .balanced, allowFallbackTiers: Bool = true, allowRelaxHighMem: Bool = true,
        keepMacAwakeInWindow: Bool = true, extendIdleGuardOnGrab: Bool = true,
        maxWindowAttempts: Int = SniperScheduleConfig.defaultWindowAttempts
    ) {
        self.enabled = enabled; self.schedule = schedule; self.cadence = cadence
        self.allowFallbackTiers = allowFallbackTiers; self.allowRelaxHighMem = allowRelaxHighMem
        self.keepMacAwakeInWindow = keepMacAwakeInWindow; self.extendIdleGuardOnGrab = extendIdleGuardOnGrab
        self.maxWindowAttempts = Self.clampWindowAttempts(maxWindowAttempts)
    }

    private enum CodingKeys: String, CodingKey {
        case enabled, schedule, cadence, allowFallbackTiers, allowRelaxHighMem, keepMacAwakeInWindow, extendIdleGuardOnGrab, maxWindowAttempts
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            enabled: try c.opt(.enabled, false),
            schedule: try c.opt(.schedule, SniperWindowSchedule(startMinute: 60, endMinute: 360, recurrence: .once)!),
            cadence: try c.opt(.cadence, .balanced),
            allowFallbackTiers: try c.opt(.allowFallbackTiers, true),
            allowRelaxHighMem: try c.opt(.allowRelaxHighMem, true),
            keepMacAwakeInWindow: try c.opt(.keepMacAwakeInWindow, true),
            extendIdleGuardOnGrab: try c.opt(.extendIdleGuardOnGrab, true),
            maxWindowAttempts: try c.opt(.maxWindowAttempts, Self.defaultWindowAttempts)
        )
    }

    public static func clampWindowAttempts(_ value: Int) -> Int { min(maxWindowAttemptsLimit, max(minWindowAttempts, value)) }
}

public enum SniperTelemetryOutcome: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case acquired, capacityMiss, rateLimited429, precondition412, rejected400, hardBlocked
}

public struct SniperTelemetryRecord: Sendable, Equatable, Hashable, Codable {
    public let timestamp: Date, hourOfDay: Int, accelerator: ColabAccelerator, outcome: SniperTelemetryOutcome
    public init(timestamp: Date, hourOfDay: Int, accelerator: ColabAccelerator, outcome: SniperTelemetryOutcome) {
        self.timestamp = timestamp; self.hourOfDay = min(23, max(0, hourOfDay))
        self.accelerator = accelerator; self.outcome = outcome
    }
}

public struct SniperHourWinRateSummary: Sendable, Equatable, Hashable {
    public let hourOfDay: Int, attempts: Int, acquisitions: Int, winRate: Double
    public init(hourOfDay: Int, attempts: Int, acquisitions: Int) {
        self.hourOfDay = hourOfDay; self.attempts = max(0, attempts); self.acquisitions = max(0, acquisitions)
        self.winRate = self.attempts > 0 ? (Double(self.acquisitions) / Double(self.attempts)) : 0.0
    }
}

public struct SniperTelemetryRingBuffer: Sendable, Equatable, Hashable, Codable {
    public static let maxRecords: Int = 500
    public private(set) var records: [SniperTelemetryRecord]

    public init(records: [SniperTelemetryRecord] = []) {
        self.records = records.count > Self.maxRecords ? Array(records.suffix(Self.maxRecords)) : records
    }

    public mutating func record(_ entry: SniperTelemetryRecord) {
        records.append(entry)
        if records.count > Self.maxRecords { records.removeFirst(records.count - Self.maxRecords) }
    }

    public func bestHours(for accelerator: ColabAccelerator? = nil, minSamples: Int = 3, limit: Int = 3) -> [SniperHourWinRateSummary] {
        guard limit > 0 else { return [] }
        let threshold = max(1, minSamples)
        var counts: [Int: (attempts: Int, wins: Int)] = [:]
        for item in records where accelerator == nil || item.accelerator == accelerator {
            var b = counts[item.hourOfDay] ?? (0, 0)
            b.attempts += 1
            if item.outcome == .acquired { b.wins += 1 }
            counts[item.hourOfDay] = b
        }
        let summaries: [SniperHourWinRateSummary] = counts.compactMap { hour, stats in
            stats.attempts >= threshold ? SniperHourWinRateSummary(hourOfDay: hour, attempts: stats.attempts, acquisitions: stats.wins) : nil
        }
        return Array(
            summaries.sorted { lhs, rhs in
                if lhs.winRate != rhs.winRate { return lhs.winRate > rhs.winRate }
                if lhs.attempts != rhs.attempts { return lhs.attempts > rhs.attempts }
                return lhs.hourOfDay < rhs.hourOfDay
            }.prefix(limit)
        )
    }
}

// MARK: - Port & Cost Guard Configuration

public enum ComputePortValidationError: String, Sendable, Equatable, Hashable, Codable, CaseIterable { case reservedByColab8080, outOfRange }

public struct ComputeGuardsConfig: Sendable, Equatable, Hashable, Codable {
    public static let minRunMinutes: Int = 15, maxRunMinutesLimit: Int = 1_440
    public static let minIdleMinutes: Int = 5, maxIdleMinutes: Int = 1_440
    /// `0` = never reclaim on idle / no run-time cap (instance is kept until the user stops it).
    public static let neverIdleShutdownMinutes: Int = 0, unlimitedMaxRunMinutes: Int = 0
    public static let sessionLifetimeCloudflareMinutes: Int = 0, minCloudflareMinutes: Int = 5, maxCloudflareMinutes: Int = 1_440

    public var maxRunMinutes: Int { didSet { maxRunMinutes = Self.clampMaxRunMinutes(maxRunMinutes) } }
    public var balanceFloorCU: Double { didSet { balanceFloorCU = nonNegativeFinite(balanceFloorCU) } }
    public var defaultIdleMinutes: Int { didSet { defaultIdleMinutes = Self.clampIdleMinutes(defaultIdleMinutes) } }
    public var defaultCloudflareMinutes: Int { didSet { defaultCloudflareMinutes = Self.clampCloudflareMinutes(defaultCloudflareMinutes) } }

    public init(maxRunMinutes: Int = ComputeGuardsConfig.unlimitedMaxRunMinutes, balanceFloorCU: Double = 5.0, defaultIdleMinutes: Int = ComputeGuardsConfig.neverIdleShutdownMinutes, defaultCloudflareMinutes: Int = ComputeGuardsConfig.sessionLifetimeCloudflareMinutes) {
        self.maxRunMinutes = Self.clampMaxRunMinutes(maxRunMinutes)
        self.balanceFloorCU = nonNegativeFinite(balanceFloorCU)
        self.defaultIdleMinutes = Self.clampIdleMinutes(defaultIdleMinutes)
        self.defaultCloudflareMinutes = Self.clampCloudflareMinutes(defaultCloudflareMinutes)
    }

    private enum CodingKeys: String, CodingKey { case maxRunMinutes, balanceFloorCU, defaultIdleMinutes, defaultCloudflareMinutes }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            maxRunMinutes: try c.opt(.maxRunMinutes, Self.unlimitedMaxRunMinutes),
            balanceFloorCU: try c.opt(.balanceFloorCU, 5.0),
            defaultIdleMinutes: try c.opt(.defaultIdleMinutes, Self.neverIdleShutdownMinutes),
            defaultCloudflareMinutes: try c.opt(.defaultCloudflareMinutes, Self.sessionLifetimeCloudflareMinutes)
        )
    }

    public static func clampIdleMinutes(_ value: Int) -> Int {
        value <= 0 ? neverIdleShutdownMinutes : min(maxIdleMinutes, max(minIdleMinutes, value))
    }

    public static func clampMaxRunMinutes(_ value: Int) -> Int {
        value <= 0 ? unlimitedMaxRunMinutes : min(maxRunMinutesLimit, max(minRunMinutes, value))
    }

    public static func clampCloudflareMinutes(_ value: Int) -> Int {
        value <= 0 ? sessionLifetimeCloudflareMinutes : min(maxCloudflareMinutes, max(minCloudflareMinutes, value))
    }
}

public struct ComputeArtifactSyncConfig: Sendable, Equatable, Hashable, Codable {
    public static let minIntervalSeconds: Int = 30, maxIntervalSeconds: Int = 600, defaultIntervalSeconds: Int = 60
    public static let defaultFolderName: String = "Himalaya Compute"

    public var enabled: Bool
    public var intervalSeconds: Int { didSet { intervalSeconds = min(Self.maxIntervalSeconds, max(Self.minIntervalSeconds, intervalSeconds)) } }
    public var localBaseDirectoryPath: String? { didSet { localBaseDirectoryPath = nonEmptyTrimmed(localBaseDirectoryPath) } }

    public init(enabled: Bool = true, intervalSeconds: Int = ComputeArtifactSyncConfig.defaultIntervalSeconds, localBaseDirectoryPath: String? = nil) {
        self.enabled = enabled
        self.intervalSeconds = min(Self.maxIntervalSeconds, max(Self.minIntervalSeconds, intervalSeconds))
        self.localBaseDirectoryPath = nonEmptyTrimmed(localBaseDirectoryPath)
    }

    private enum CodingKeys: String, CodingKey { case enabled, intervalSeconds, localBaseDirectoryPath }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(enabled: try c.opt(.enabled, true), intervalSeconds: try c.opt(.intervalSeconds, Self.defaultIntervalSeconds), localBaseDirectoryPath: try c.decodeIfPresent(String.self, forKey: .localBaseDirectoryPath))
    }

    public func resolvedBaseDirectoryURL(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        if let custom = localBaseDirectoryPath, !custom.isEmpty {
            return URL(fileURLWithPath: NSString(string: custom).expandingTildeInPath, isDirectory: true)
        }
        return homeDirectory.appendingPathComponent("Downloads", isDirectory: true).appendingPathComponent(Self.defaultFolderName, isDirectory: true)
    }

    public static func defaultRemoteDirectory(for recipe: ComputeRecipe, driveMounted: Bool) -> String? {
        switch recipe {
        case .comfyui: driveMounted ? "/content/drive/MyDrive/Himalaya/ComfyUI" : "/content/ComfyUI/output"
        case .notebook: "/content"
        case .llm: nil
        }
    }

    public static func defaultExcludedDirectories(for recipe: ComputeRecipe) -> [String] {
        switch recipe {
        case .comfyui: ["checkpoints", "models", "loras", "vae", "clip", "unet", "controlnet", "embeddings", "temp", ".git", "__pycache__", ".ipynb_checkpoints"]
        case .notebook: ["drive", "sample_data", "ComfyUI", ".config", ".cache", ".local", ".git", ".ipynb_checkpoints", "__pycache__", "lost+found"]
        case .llm: [".git", ".cache", "__pycache__"]
        }
    }

    public static func sessionFolderName(recipe: ComputeRecipe, sessionName: String?, endpoint: String) -> String {
        let raw = nonEmptyTrimmed(sessionName) ?? endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let sanitized = String(raw.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" }).trimmingCharacters(in: CharacterSet(charactersIn: "-_"))
        return "\(recipe.rawValue)-\(sanitized.isEmpty ? "session" : String(sanitized.prefix(48)))"
    }
}

/// Explicit `llama-server` context length preset (`Auto` selects 16K–64K by GPU VRAM).
public enum ComputeContextLengthOption: String, Sendable, Equatable, Hashable, Codable, CaseIterable, Identifiable {
    case auto, k32, k64, k128, k256, k512, m1

    public var id: String { rawValue }

    /// Explicit token count when a fixed preset is selected, or `nil` for `.auto`.
    public var tokenCount: Int? {
        switch self {
        case .auto: nil
        case .k32: 32_768
        case .k64: 65_536
        case .k128: 131_072
        case .k256: 262_144
        case .k512: 524_288
        case .m1: 1_048_576
        }
    }

    public var shortLabel: String {
        switch self {
        case .auto: "Auto"
        case .k32: "32K"
        case .k64: "64K"
        case .k128: "128K"
        case .k256: "256K"
        case .k512: "512K"
        case .m1: "1M"
        }
    }

    public static func matching(tokenCount: Int) -> ComputeContextLengthOption? {
        allCases.first { $0.tokenCount == tokenCount }
    }
}

public struct ComputeDraftConfig: Sendable, Equatable, Hashable, Codable {
    public static let minAllowedPort: Int = 1024, maxAllowedPort: Int = 65535, forbiddenColabRuntimePort: Int = 8080

    public var recipe: ComputeRecipe, accelerator: ColabAccelerator, require80GB: Bool, requestHighMem: Bool, modelID: String
    public var customModelRepoID: String? { didSet { customModelRepoID = nonEmptyTrimmed(customModelRepoID) } }
    public var quantization: QuantizationPreset, contextLength: ComputeContextLengthOption
    public var mountDrive: Bool, localPort: Int, enableCloudflareTunnel: Bool
    public var cloudflareExposureMinutes: Int { didSet { cloudflareExposureMinutes = ComputeGuardsConfig.clampCloudflareMinutes(cloudflareExposureMinutes) } }
    public var idleShutdownMinutes: Int { didSet { idleShutdownMinutes = ComputeGuardsConfig.clampIdleMinutes(idleShutdownMinutes) } }
    public var saveBeforeShutdown: Bool
    public var extraLlamaArgs: String

    public init(
        recipe: ComputeRecipe, accelerator: ColabAccelerator, require80GB: Bool, requestHighMem: Bool = false,
        modelID: String, customModelRepoID: String? = nil, quantization: QuantizationPreset = .auto,
        contextLength: ComputeContextLengthOption = .auto,
        mountDrive: Bool? = nil, localPort: Int, enableCloudflareTunnel: Bool = true,
        cloudflareExposureMinutes: Int = ComputeGuardsConfig.sessionLifetimeCloudflareMinutes,
        idleShutdownMinutes: Int = ComputeGuardsConfig.neverIdleShutdownMinutes, saveBeforeShutdown: Bool = true,
        extraLlamaArgs: String = ""
    ) {
        self.recipe = recipe; self.accelerator = accelerator; self.require80GB = require80GB; self.requestHighMem = requestHighMem
        self.modelID = modelID; self.customModelRepoID = nonEmptyTrimmed(customModelRepoID)
        self.quantization = quantization; self.contextLength = contextLength
        self.mountDrive = mountDrive ?? recipe.defaultMountDrive; self.localPort = localPort; self.enableCloudflareTunnel = enableCloudflareTunnel
        self.cloudflareExposureMinutes = ComputeGuardsConfig.clampCloudflareMinutes(cloudflareExposureMinutes)
        self.idleShutdownMinutes = ComputeGuardsConfig.clampIdleMinutes(idleShutdownMinutes)
        self.saveBeforeShutdown = saveBeforeShutdown
        self.extraLlamaArgs = extraLlamaArgs
    }

    private enum CodingKeys: String, CodingKey {
        case recipe, accelerator, require80GB, requestHighMem, modelID, customModelRepoID, quantization, contextLength
        case mountDrive, localPort, enableCloudflareTunnel, cloudflareExposureMinutes, idleShutdownMinutes, saveBeforeShutdown
        case extraLlamaArgs
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let recipe = try c.decode(ComputeRecipe.self, forKey: .recipe)
        self.init(
            recipe: recipe, accelerator: try c.decode(ColabAccelerator.self, forKey: .accelerator),
            require80GB: try c.opt(.require80GB, recipe.defaultRequire80GB),
            requestHighMem: try c.opt(.requestHighMem, false),
            modelID: try c.opt(.modelID, recipe.defaultModelID),
            customModelRepoID: try c.decodeIfPresent(String.self, forKey: .customModelRepoID),
            quantization: try c.opt(.quantization, .auto),
            contextLength: try c.opt(.contextLength, .auto),
            mountDrive: try c.opt(.mountDrive, recipe.defaultMountDrive),
            localPort: try c.opt(.localPort, recipe.defaultLocalPort),
            enableCloudflareTunnel: try c.opt(.enableCloudflareTunnel, true),
            cloudflareExposureMinutes: try c.opt(.cloudflareExposureMinutes, ComputeGuardsConfig.sessionLifetimeCloudflareMinutes),
            idleShutdownMinutes: try c.opt(.idleShutdownMinutes, ComputeGuardsConfig.neverIdleShutdownMinutes),
            saveBeforeShutdown: try c.opt(.saveBeforeShutdown, true),
            extraLlamaArgs: try c.opt(.extraLlamaArgs, "")
        )
    }

    public var extraLlamaArgsValidationError: ColabLlamaArgsValidationError? { ColabLlamaArgsSanitizer.validate(extraLlamaArgs) }
    public var isExtraLlamaArgsValid: Bool { extraLlamaArgsValidationError == nil }

    /// Explicit `-c` / `--ctx-size` token override parsed from `extraLlamaArgs` (`0` means model native max).
    public var extraLlamaContextOverride: Int? {
        ColabLlamaArgsSanitizer.extractContextSizeOverride(from: extraLlamaArgs)
    }

    /// Effective UI preset reflecting an exact `-c` / `--ctx-size` preset override (e.g. `-c 262144` -> `.k256`),
    /// falling back to the structured `contextLength` option when absent or non-preset (e.g. `-c 0`).
    public var effectiveContextLengthPreset: ComputeContextLengthOption {
        extraLlamaContextOverride.flatMap(ComputeContextLengthOption.matching(tokenCount:)) ?? contextLength
    }

    /// Resolves effective target context tokens for host VRAM estimation, remote `swapd.py`, and Coding Agents.
    /// Priority: explicit `extraLlamaArgs` (`-c`/`--ctx-size`) -> `contextLength` selector -> GPU auto recommendation.
    public func resolvedTargetContextWindow(
        measuredVRAMGB: Double?,
        modelMaxContextTokens: Int? = nil
    ) -> Int {
        let autoCtx = CodingAgentEndpointDescriptor.recommendedContextWindow(
            measuredVRAMGB: measuredVRAMGB,
            accelerator: accelerator
        )
        if let override = extraLlamaContextOverride {
            if override > 0 { return override }
            if override == 0 {
                if let maxCtx = modelMaxContextTokens, maxCtx > 0 { return maxCtx }
                return autoCtx
            }
        }
        if let explicit = contextLength.tokenCount {
            if let maxCtx = modelMaxContextTokens, maxCtx > 0 { return min(explicit, maxCtx) }
            return explicit
        }
        if let maxCtx = modelMaxContextTokens, maxCtx > 0 { return min(autoCtx, maxCtx) }
        return autoCtx
    }

    public var isCloudflareSessionLifetime: Bool { cloudflareExposureMinutes == ComputeGuardsConfig.sessionLifetimeCloudflareMinutes }

    public static func defaultConfig(for recipe: ComputeRecipe, guards: ComputeGuardsConfig = ComputeGuardsConfig()) -> ComputeDraftConfig {
        ComputeDraftConfig(recipe: recipe, accelerator: recipe.defaultAccelerator, require80GB: recipe.defaultRequire80GB, modelID: recipe.defaultModelID, mountDrive: recipe.defaultMountDrive, localPort: recipe.defaultLocalPort, cloudflareExposureMinutes: guards.defaultCloudflareMinutes, idleShutdownMinutes: guards.defaultIdleMinutes)
    }

    public static func validatePort(_ port: Int) -> ComputePortValidationError? {
        port == forbiddenColabRuntimePort ? .reservedByColab8080 : ((port < minAllowedPort || port > maxAllowedPort) ? .outOfRange : nil)
    }

    public var portValidationError: ComputePortValidationError? { Self.validatePort(localPort) }
    public var isPortValid: Bool { portValidationError == nil }
    public var effectiveRequire80GB: Bool { accelerator.supports80GBStrictFilter && require80GB }
    public var effectiveHighMem: Bool { accelerator.effectiveHighMemFlag(requested: requestHighMem) }
    public var effectiveSaveBeforeShutdown: Bool { mountDrive && saveBeforeShutdown }
}

// MARK: - Anti-Accidental Release Token & Active Run Lease Anchor

/// Explicit user-authorization token required to destroy/unassign a live billed Colab GPU.
/// Prevents error paths, timeouts, Esc presses, or app-termination cancellations from accidentally unassigning a GPU.
public struct UserReleaseToken: Sendable, Equatable, Hashable {
    public enum Source: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
        case stopConfirmationSheet
        case orphanRowConfirmation
        case explicitGuardShutdown
    }

    public let source: Source
    public let endpoint: String?
    public let issuedAt: Date

    public init(source: Source, endpoint: String? = nil, issuedAt: Date = Date()) {
        self.source = source
        self.endpoint = nonEmptyTrimmed(endpoint)
        self.issuedAt = issuedAt
    }

    /// Returns `true` iff this token authorizes releasing `targetEndpoint`.
    public func authorizes(endpoint targetEndpoint: String) -> Bool {
        guard let normalized = nonEmptyTrimmed(targetEndpoint) else { return false }
        if let bound = endpoint {
            return bound == normalized
        }
        return true
    }
}

// MARK: - Compute Slot Identity

/// Stable identifier for an isolated Colab compute slot.
/// Legacy single-slot persisted state migrates losslessly onto `.primary`.
public struct ComputeSlotID: Sendable, Equatable, Hashable, Codable, CustomStringConvertible, Identifiable, CodingKeyRepresentable {
    private struct StringCodingKey: CodingKey {
        let stringValue: String
        let intValue: Int?

        init?(stringValue: String) {
            self.stringValue = stringValue
            self.intValue = Int(stringValue)
        }

        init?(intValue: Int) {
            self.stringValue = String(intValue)
            self.intValue = intValue
        }

        init(unchecked stringValue: String) {
            self.stringValue = stringValue
            self.intValue = Int(stringValue)
        }
    }

    public static let primaryRawValue = "primary"
    public static let primary = ComputeSlotID(uncheckedRawValue: primaryRawValue)

    public let rawValue: String

    public var id: String { rawValue }
    public var description: String { rawValue }
    public var isPrimary: Bool { self == .primary }

    private init(uncheckedRawValue: String) {
        self.rawValue = uncheckedRawValue
    }

    public init?(_ rawValue: String) {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard !trimmed.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else {
            return nil
        }
        self.rawValue = trimmed
    }

    public static func generate() -> ComputeSlotID {
        ComputeSlotID(uncheckedRawValue: "slot-\(UUID().uuidString.lowercased())")
    }

    public var codingKey: any CodingKey {
        StringCodingKey(unchecked: rawValue)
    }

    public init?<T: CodingKey>(codingKey: T) {
        self.init(codingKey.stringValue)
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        guard let parsed = ComputeSlotID(raw) else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "ComputeSlotID must be a non-empty string without control characters"
            )
        }
        self = parsed
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// Minimal persisted control-plane anchor for an active Colab GPU lease.
/// Written immediately when an endpoint is acquired and cleared only upon verified release or authoritative absence.
/// Runtime model/quant/pid/deadline truth lives remotely in `/tmp/himalaya/workload.json`.
public struct ActiveRunLease: Sendable, Equatable, Hashable, Codable {
    public let slotID: ComputeSlotID
    public let accountID: String
    public let endpoint: String
    public let sessionName: String?
    public let accelerator: ColabAccelerator
    public let localPort: Int
    public let recipe: ComputeRecipe
    public let enableCloudflare: Bool
    public let acquiredAt: Date
    public let shuttleState: RemoteOwnerLeaseState?
    public let lastKnownLeaseEpoch: Int?
    public let handedOffToDeviceName: String?
    public let contextLength: ComputeContextLengthOption?
    public let extraLlamaArgs: String?

    public init(
        slotID: ComputeSlotID = .primary,
        accountID: String,
        endpoint: String,
        sessionName: String? = nil,
        accelerator: ColabAccelerator,
        localPort: Int,
        recipe: ComputeRecipe,
        enableCloudflare: Bool = true,
        acquiredAt: Date = Date(),
        shuttleState: RemoteOwnerLeaseState? = nil,
        lastKnownLeaseEpoch: Int? = nil,
        handedOffToDeviceName: String? = nil,
        contextLength: ComputeContextLengthOption? = nil,
        extraLlamaArgs: String? = nil
    ) {
        self.slotID = slotID
        self.accountID = accountID.trimmingCharacters(in: .whitespacesAndNewlines)
        self.endpoint = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        self.sessionName = nonEmptyTrimmed(sessionName)
        self.accelerator = accelerator
        self.localPort = localPort
        self.recipe = recipe
        self.enableCloudflare = enableCloudflare
        self.acquiredAt = acquiredAt
        self.shuttleState = shuttleState
        self.lastKnownLeaseEpoch = lastKnownLeaseEpoch.flatMap { $0 >= 0 ? $0 : nil }
        self.handedOffToDeviceName = nonEmptyTrimmed(handedOffToDeviceName)
        self.contextLength = contextLength
        self.extraLlamaArgs = nonEmptyTrimmed(extraLlamaArgs)
    }

    public var isValid: Bool {
        !slotID.rawValue.isEmpty && !accountID.isEmpty && !endpoint.isEmpty && ComputeDraftConfig.validatePort(localPort) == nil
    }

    private enum CodingKeys: String, CodingKey {
        case slotID, accountID, endpoint, sessionName, accelerator, localPort, recipe, enableCloudflare, acquiredAt
        case shuttleState, lastKnownLeaseEpoch, handedOffToDeviceName, contextLength, extraLlamaArgs
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let slotID = try c.decodeIfPresent(ComputeSlotID.self, forKey: .slotID) ?? .primary
        let rawAccountID = try c.decode(String.self, forKey: .accountID)
        let rawEndpoint = try c.decode(String.self, forKey: .endpoint)
        guard let acct = nonEmptyTrimmed(rawAccountID) else {
            throw DecodingError.dataCorruptedError(forKey: .accountID, in: c, debugDescription: "ActiveRunLease.accountID must be non-empty")
        }
        guard let ep = nonEmptyTrimmed(rawEndpoint) else {
            throw DecodingError.dataCorruptedError(forKey: .endpoint, in: c, debugDescription: "ActiveRunLease.endpoint must be non-empty")
        }
        let recipe = try c.decode(ComputeRecipe.self, forKey: .recipe)
        let accelerator = try c.decode(ColabAccelerator.self, forKey: .accelerator)
        let port = try c.opt(.localPort, recipe.defaultLocalPort)
        self.init(
            slotID: slotID,
            accountID: acct,
            endpoint: ep,
            sessionName: try c.decodeIfPresent(String.self, forKey: .sessionName),
            accelerator: accelerator,
            localPort: port,
            recipe: recipe,
            enableCloudflare: try c.opt(.enableCloudflare, true),
            acquiredAt: try c.opt(.acquiredAt, Date()),
            shuttleState: try c.decodeIfPresent(RemoteOwnerLeaseState.self, forKey: .shuttleState),
            lastKnownLeaseEpoch: try c.decodeIfPresent(Int.self, forKey: .lastKnownLeaseEpoch),
            handedOffToDeviceName: try c.decodeIfPresent(String.self, forKey: .handedOffToDeviceName),
            contextLength: try c.decodeIfPresent(ComputeContextLengthOption.self, forKey: .contextLength),
            extraLlamaArgs: try c.decodeIfPresent(String.self, forKey: .extraLlamaArgs)
        )
    }
}

// MARK: - Multi-Slot Persisted State & Lossless Legacy Migration

/// Persisted armed scheduled-sniper payload for a single compute slot.
public struct ArmedSniperPersistedState: Codable, Sendable, Equatable, Hashable {
    public var schedule: SniperWindowSchedule
    public var cadence: SniperCadence
    public var candidates: [SniperCandidate]
    public var maxAttempts: Int
    public var keepMacAwake: Bool
    public var windowStartAt: Date
    public var windowEndAt: Date
    public var confirmedUnknownVRAM: Bool

    public init(
        schedule: SniperWindowSchedule,
        cadence: SniperCadence,
        candidates: [SniperCandidate],
        maxAttempts: Int,
        keepMacAwake: Bool,
        windowStartAt: Date,
        windowEndAt: Date,
        confirmedUnknownVRAM: Bool
    ) {
        self.schedule = schedule
        self.cadence = cadence
        self.candidates = candidates
        self.maxAttempts = maxAttempts
        self.keepMacAwake = keepMacAwake
        self.windowStartAt = windowStartAt
        self.windowEndAt = windowEndAt
        self.confirmedUnknownVRAM = confirmedUnknownVRAM
    }

    public var isValid: Bool {
        !candidates.isEmpty && maxAttempts > 0 && windowEndAt > windowStartAt
    }
}

/// Minimal persisted slot descriptor storing only load-bearing configuration and account binding per slot.
public struct ComputeSlotPersistedDescriptor: Codable, Sendable, Equatable, Hashable, Identifiable {
    public let slotID: ComputeSlotID
    public var draftConfig: ComputeDraftConfig
    public var accountID: String?

    public var id: ComputeSlotID { slotID }

    public init(
        slotID: ComputeSlotID,
        draftConfig: ComputeDraftConfig,
        accountID: String? = nil
    ) {
        self.slotID = slotID
        self.draftConfig = draftConfig
        self.accountID = nonEmptyTrimmed(accountID)
    }

    private enum CodingKeys: String, CodingKey {
        case slotID, draftConfig, accountID
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let slotID = try c.decode(ComputeSlotID.self, forKey: .slotID)
        let draftConfig = try c.decode(ComputeDraftConfig.self, forKey: .draftConfig)
        self.init(
            slotID: slotID,
            draftConfig: draftConfig,
            accountID: try c.decodeIfPresent(String.self, forKey: .accountID)
        )
    }
}

private struct LossyDecodableElement<Element: Decodable>: Decodable {
    let value: Element?

    init(from decoder: any Decoder) throws {
        self.value = try? Element(from: decoder)
    }
}

/// Fault-tolerant persisted Compute state supporting multi-slot leases/snipers with lossless legacy single-slot migration.
/// One corrupt lease, sniper entry, run history entry, custom model, or metadata entry never drops healthy siblings.
public struct ComputePersistedState: Codable, Sendable, Equatable {
    public static let currentMetadataCacheVersion = 3
    public static let currentDriveDefaultMigrationVersion = 1

    public var draftConfig: ComputeDraftConfig
    public var guardsConfig: ComputeGuardsConfig
    public var artifactSyncConfig: ComputeArtifactSyncConfig
    public var recentRuns: [ComputeRunHistoryEntry]
    public var agentPreferences: CodingAgentBindingPreferences
    public var savedCustomModels: [ComputeCustomModelEntry]
    public var favoriteModelKeys: [String]
    public var customModelMetadataCache: [String: ComputeModelSpec]
    public var customModelMetadataCacheVersion: Int
    public var driveDefaultMigrationVersion: Int
    public var autoRetryOnAllocationFailure: Bool
    public var sniperScheduleConfig: SniperScheduleConfig
    public var sniperTelemetry: SniperTelemetryRingBuffer
    public var activeRunLeases: [ActiveRunLease]
    public var armedSnipersBySlot: [ComputeSlotID: ArmedSniperPersistedState]
    public var slotDescriptors: [ComputeSlotPersistedDescriptor]
    public var codingAgentOwnerSlotID: ComputeSlotID?
    public var selectedSlotID: ComputeSlotID?
    public var customColabPath: String?
    public var larkWebhookConfig: ColabLarkWebhookConfig

    /// Source-compatible bridge for legacy single-slot callers.
    public var activeRunLease: ActiveRunLease? {
        get {
            activeRunLeases.first(where: { $0.slotID == .primary }) ?? activeRunLeases.first
        }
        set {
            if let lease = newValue {
                guard lease.isValid else {
                    activeRunLeases.removeAll { $0.slotID == lease.slotID }
                    return
                }
                var updated = activeRunLeases.filter { $0.slotID != lease.slotID && $0.endpoint != lease.endpoint }
                updated.insert(lease, at: 0)
                activeRunLeases = updated
            } else {
                if activeRunLeases.contains(where: { $0.slotID == .primary }) {
                    activeRunLeases.removeAll { $0.slotID == .primary }
                } else if !activeRunLeases.isEmpty {
                    activeRunLeases.removeFirst()
                }
            }
        }
    }

    /// Source-compatible bridge for legacy single-slot sniper callers.
    public var armedSniperState: ArmedSniperPersistedState? {
        get {
            if let primary = armedSnipersBySlot[.primary] { return primary }
            guard let firstKey = armedSnipersBySlot.keys.sorted(by: { $0.rawValue < $1.rawValue }).first else { return nil }
            return armedSnipersBySlot[firstKey]
        }
        set {
            if let sniper = newValue {
                if sniper.isValid {
                    armedSnipersBySlot[.primary] = sniper
                } else {
                    armedSnipersBySlot.removeValue(forKey: .primary)
                }
            } else {
                if armedSnipersBySlot[.primary] != nil {
                    armedSnipersBySlot.removeValue(forKey: .primary)
                } else if let firstKey = armedSnipersBySlot.keys.sorted(by: { $0.rawValue < $1.rawValue }).first {
                    armedSnipersBySlot.removeValue(forKey: firstKey)
                }
            }
        }
    }

    public init(
        draftConfig: ComputeDraftConfig = .defaultConfig(for: .llm),
        guardsConfig: ComputeGuardsConfig = ComputeGuardsConfig(),
        artifactSyncConfig: ComputeArtifactSyncConfig = ComputeArtifactSyncConfig(),
        recentRuns: [ComputeRunHistoryEntry] = [],
        agentPreferences: CodingAgentBindingPreferences = CodingAgentBindingPreferences(),
        savedCustomModels: [ComputeCustomModelEntry] = [],
        favoriteModelKeys: [String] = [],
        customModelMetadataCache: [String: ComputeModelSpec] = [:],
        customModelMetadataCacheVersion: Int = ComputePersistedState.currentMetadataCacheVersion,
        driveDefaultMigrationVersion: Int = ComputePersistedState.currentDriveDefaultMigrationVersion,
        autoRetryOnAllocationFailure: Bool = false,
        sniperScheduleConfig: SniperScheduleConfig = SniperScheduleConfig(),
        sniperTelemetry: SniperTelemetryRingBuffer = SniperTelemetryRingBuffer(),
        armedSnipersBySlot: [ComputeSlotID: ArmedSniperPersistedState] = [:],
        armedSniperState: ArmedSniperPersistedState? = nil,
        customColabPath: String? = nil,
        activeRunLeases: [ActiveRunLease] = [],
        activeRunLease: ActiveRunLease? = nil,
        slotDescriptors: [ComputeSlotPersistedDescriptor] = [],
        codingAgentOwnerSlotID: ComputeSlotID? = nil,
        selectedSlotID: ComputeSlotID? = nil,
        larkWebhookConfig: ColabLarkWebhookConfig = ColabLarkWebhookConfig()
    ) {
        self.draftConfig = draftConfig
        self.guardsConfig = guardsConfig
        self.artifactSyncConfig = artifactSyncConfig
        self.recentRuns = recentRuns
        self.agentPreferences = agentPreferences
        self.savedCustomModels = savedCustomModels
        self.favoriteModelKeys = favoriteModelKeys
        self.customModelMetadataCache = customModelMetadataCache
        self.customModelMetadataCacheVersion = customModelMetadataCacheVersion
        self.driveDefaultMigrationVersion = driveDefaultMigrationVersion
        self.autoRetryOnAllocationFailure = autoRetryOnAllocationFailure
        self.sniperScheduleConfig = sniperScheduleConfig
        self.sniperTelemetry = sniperTelemetry
        self.customColabPath = nonEmptyTrimmed(customColabPath)

        let rawLeases = activeRunLeases.isEmpty ? (activeRunLease.map { [$0] } ?? []) : activeRunLeases
        self.activeRunLeases = Self.sanitizeLeases(rawLeases)

        var validSnipers: [ComputeSlotID: ArmedSniperPersistedState] = [:]
        if !armedSnipersBySlot.isEmpty {
            for (slotID, sniper) in armedSnipersBySlot where sniper.isValid {
                validSnipers[slotID] = sniper
            }
        } else if let legacySniper = armedSniperState, legacySniper.isValid {
            validSnipers[.primary] = legacySniper
        }
        self.armedSnipersBySlot = validSnipers
        self.slotDescriptors = Self.sanitizeDescriptors(slotDescriptors)
        self.codingAgentOwnerSlotID = codingAgentOwnerSlotID
        self.selectedSlotID = selectedSlotID
        self.larkWebhookConfig = larkWebhookConfig
    }

    private enum CodingKeys: String, CodingKey {
        case draftConfig, guardsConfig, artifactSyncConfig, recentRuns, agentPreferences
        case savedCustomModels, favoriteModelKeys, customModelMetadataCache, customModelMetadataCacheVersion
        case driveDefaultMigrationVersion
        case autoRetryOnAllocationFailure, sniperScheduleConfig, sniperTelemetry
        case activeRunLeases, armedSnipersBySlot, slotDescriptors, codingAgentOwnerSlotID, selectedSlotID
        case customColabPath, larkWebhookConfig
        // Legacy singular keys (read-only migration fallback)
        case activeRunLease, armedSniperState
    }

    private enum LegacyKeys: String, CodingKey {
        case autoRetryInterval
    }

    private static func sanitizeLeases(_ leases: [ActiveRunLease]) -> [ActiveRunLease] {
        var result: [ActiveRunLease] = []
        var seenSlotIDs = Set<ComputeSlotID>()
        var seenEndpoints = Set<String>()
        for lease in leases where lease.isValid {
            guard !seenSlotIDs.contains(lease.slotID),
                  !seenEndpoints.contains(lease.endpoint)
            else { continue }
            seenSlotIDs.insert(lease.slotID)
            seenEndpoints.insert(lease.endpoint)
            result.append(lease)
        }
        return result
    }

    private static func sanitizeDescriptors(_ descriptors: [ComputeSlotPersistedDescriptor]) -> [ComputeSlotPersistedDescriptor] {
        var result: [ComputeSlotPersistedDescriptor] = []
        var seenSlotIDs = Set<ComputeSlotID>()
        for desc in descriptors where seenSlotIDs.insert(desc.slotID).inserted {
            result.append(desc)
        }
        return result
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        draftConfig = try c.decode(ComputeDraftConfig.self, forKey: .draftConfig)
        guardsConfig = try c.decode(ComputeGuardsConfig.self, forKey: .guardsConfig)
        artifactSyncConfig = (try? c.decodeIfPresent(ComputeArtifactSyncConfig.self, forKey: .artifactSyncConfig)) ?? ComputeArtifactSyncConfig()
        recentRuns = ((try? c.decodeIfPresent([LossyDecodableElement<ComputeRunHistoryEntry>].self, forKey: .recentRuns)) ?? []).compactMap(\.value)
        agentPreferences = (try? c.decodeIfPresent(CodingAgentBindingPreferences.self, forKey: .agentPreferences)) ?? CodingAgentBindingPreferences()
        savedCustomModels = ((try? c.decodeIfPresent([LossyDecodableElement<ComputeCustomModelEntry>].self, forKey: .savedCustomModels)) ?? []).compactMap(\.value)
        favoriteModelKeys = (try? c.decodeIfPresent([String].self, forKey: .favoriteModelKeys)) ?? []

        let cacheVer = (try? c.decodeIfPresent(Int.self, forKey: .customModelMetadataCacheVersion)) ?? 0
        customModelMetadataCacheVersion = Self.currentMetadataCacheVersion
        var validCache: [String: ComputeModelSpec] = [:]
        for (k, wrapped) in (try? c.decodeIfPresent([String: LossyDecodableElement<ComputeModelSpec>].self, forKey: .customModelMetadataCache)) ?? [:] {
            guard let spec = wrapped.value, let canonical = CanonicalHFRepoID(k) else { continue }
            if cacheVer < 2, let weights = spec.weightsGBByQuant, !weights.isEmpty {
                let vals = weights.values
                let minW = vals.min() ?? 0
                let maxW = vals.max() ?? 0
                let hasTinyWeight = minW <= 3.0
                let hasRatioAnomaly = minW > 0 && (maxW / minW) > 3.5
                let q8 = weights[.q8_0], q6 = weights[.q6_K], q4 = weights[.q4_K_M]
                let isInverted = (q8 != nil && q6 != nil && q8! < q6!)
                    || (q8 != nil && q4 != nil && q8! < q4!)
                    || (q6 != nil && q4 != nil && q6! < q4!)
                if hasTinyWeight || hasRatioAnomaly || isInverted {
                    continue
                }
            }
            validCache[canonical.normalizedKey] = spec
        }
        customModelMetadataCache = validCache

        autoRetryOnAllocationFailure = (try? c.decodeIfPresent(Bool.self, forKey: .autoRetryOnAllocationFailure)) ?? false
        if let decoded = try? c.decodeIfPresent(SniperScheduleConfig.self, forKey: .sniperScheduleConfig) {
            sniperScheduleConfig = decoded
        } else if let lc = try? decoder.container(keyedBy: LegacyKeys.self), let i = try? lc.decodeIfPresent(Int.self, forKey: .autoRetryInterval) {
            sniperScheduleConfig = SniperScheduleConfig(cadence: i <= 30 ? .balanced : (i <= 60 ? .steady : .conservative))
        } else if let lc = try? decoder.container(keyedBy: LegacyKeys.self), let s = try? lc.decodeIfPresent(String.self, forKey: .autoRetryInterval) {
            sniperScheduleConfig = SniperScheduleConfig(cadence: (s == "seconds30" || s == "30") ? .balanced : ((s == "minute1" || s == "60") ? .steady : .conservative))
        } else {
            sniperScheduleConfig = SniperScheduleConfig()
        }
        sniperTelemetry = (try? c.decodeIfPresent(SniperTelemetryRingBuffer.self, forKey: .sniperTelemetry)) ?? SniperTelemetryRingBuffer()
        customColabPath = nonEmptyTrimmed((try? c.decodeIfPresent(String.self, forKey: .customColabPath)) ?? nil)

        // Multi-slot leases with per-element lossy recovery and lossless legacy singular fallback.
        if c.contains(.activeRunLeases),
           let rawLeases = (try? c.decodeIfPresent([LossyDecodableElement<ActiveRunLease>].self, forKey: .activeRunLeases)) ?? nil {
            activeRunLeases = Self.sanitizeLeases(rawLeases.compactMap(\.value))
        } else if let legacyLease = (try? c.decodeIfPresent(ActiveRunLease.self, forKey: .activeRunLease)) ?? nil,
                  legacyLease.isValid {
            activeRunLeases = [legacyLease]
        } else {
            activeRunLeases = []
        }

        // Multi-slot armed snipers with per-entry lossy recovery and lossless legacy singular fallback.
        if c.contains(.armedSnipersBySlot),
           let rawSnipers = (try? c.decodeIfPresent([String: LossyDecodableElement<ArmedSniperPersistedState>].self, forKey: .armedSnipersBySlot)) ?? nil {
            var recovered: [ComputeSlotID: ArmedSniperPersistedState] = [:]
            for (rawKey, wrapped) in rawSnipers.sorted(by: { $0.key < $1.key }) {
                guard let slotID = ComputeSlotID(rawKey),
                      let sniper = wrapped.value,
                      sniper.isValid
                else { continue }
                if recovered[slotID] == nil || rawKey == slotID.rawValue {
                    recovered[slotID] = sniper
                }
            }
            armedSnipersBySlot = recovered
        } else if let legacySniper = (try? c.decodeIfPresent(ArmedSniperPersistedState.self, forKey: .armedSniperState)) ?? nil,
                  legacySniper.isValid {
            armedSnipersBySlot = [.primary: legacySniper]
        } else {
            armedSnipersBySlot = [:]
        }

        let rawDescriptors = ((try? c.decodeIfPresent([LossyDecodableElement<ComputeSlotPersistedDescriptor>].self, forKey: .slotDescriptors)) ?? []).compactMap(\.value)
        var sanitizedDescriptors = Self.sanitizeDescriptors(rawDescriptors)

        // One-time migration: prior versions defaulted `mountDrive = true` for all recipes including `.llm`
        // (which does not use Google Drive). Clear legacy `.llm` `mountDrive` once without overriding future explicit opt-ins.
        let persistedDriveMigVer = (try? c.decodeIfPresent(Int.self, forKey: .driveDefaultMigrationVersion)) ?? 0
        driveDefaultMigrationVersion = Self.currentDriveDefaultMigrationVersion
        if persistedDriveMigVer < Self.currentDriveDefaultMigrationVersion {
            if draftConfig.recipe == .llm && draftConfig.mountDrive {
                draftConfig.mountDrive = false
                draftConfig.saveBeforeShutdown = false
            }
            for idx in sanitizedDescriptors.indices where sanitizedDescriptors[idx].draftConfig.recipe == .llm && sanitizedDescriptors[idx].draftConfig.mountDrive {
                sanitizedDescriptors[idx].draftConfig.mountDrive = false
                sanitizedDescriptors[idx].draftConfig.saveBeforeShutdown = false
            }
        }
        slotDescriptors = sanitizedDescriptors
        codingAgentOwnerSlotID = (try? c.decodeIfPresent(ComputeSlotID.self, forKey: .codingAgentOwnerSlotID)) ?? nil
        selectedSlotID = (try? c.decodeIfPresent(ComputeSlotID.self, forKey: .selectedSlotID)) ?? nil
        larkWebhookConfig = (try? c.decodeIfPresent(ColabLarkWebhookConfig.self, forKey: .larkWebhookConfig)) ?? ColabLarkWebhookConfig()
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(draftConfig, forKey: .draftConfig)
        try c.encode(guardsConfig, forKey: .guardsConfig)
        try c.encode(artifactSyncConfig, forKey: .artifactSyncConfig)
        try c.encode(recentRuns, forKey: .recentRuns)
        try c.encode(agentPreferences, forKey: .agentPreferences)
        try c.encode(savedCustomModels, forKey: .savedCustomModels)
        try c.encode(favoriteModelKeys, forKey: .favoriteModelKeys)
        try c.encode(customModelMetadataCache, forKey: .customModelMetadataCache)
        try c.encode(customModelMetadataCacheVersion, forKey: .customModelMetadataCacheVersion)
        try c.encode(driveDefaultMigrationVersion, forKey: .driveDefaultMigrationVersion)
        try c.encode(autoRetryOnAllocationFailure, forKey: .autoRetryOnAllocationFailure)
        try c.encode(sniperScheduleConfig, forKey: .sniperScheduleConfig)
        try c.encode(sniperTelemetry, forKey: .sniperTelemetry)
        try c.encode(activeRunLeases, forKey: .activeRunLeases)
        try c.encode(armedSnipersBySlot, forKey: .armedSnipersBySlot)
        try c.encode(slotDescriptors, forKey: .slotDescriptors)
        try c.encodeIfPresent(codingAgentOwnerSlotID, forKey: .codingAgentOwnerSlotID)
        try c.encodeIfPresent(selectedSlotID, forKey: .selectedSlotID)
        try c.encodeIfPresent(customColabPath, forKey: .customColabPath)
        try c.encode(larkWebhookConfig, forKey: .larkWebhookConfig)
    }
}

// MARK: - Accounts, Usage, Sessions & History

public struct ComputeAccountSummary: Sendable, Equatable, Hashable, Codable, Identifiable {
    public let id: String, email: String
    public var isActive: Bool, isExpired: Bool, lastKnownBalanceCU: Double?, lastSyncedAt: Date?

    public init(id: String, email: String, isActive: Bool, isExpired: Bool, lastKnownBalanceCU: Double? = nil, lastSyncedAt: Date? = nil) {
        self.id = id; self.email = email; self.isActive = isActive; self.isExpired = isExpired
        self.lastKnownBalanceCU = lastKnownBalanceCU; self.lastSyncedAt = lastSyncedAt
    }
}

public struct ComputeUsageSnapshot: Sendable, Equatable, Hashable, Codable {
    public let balanceCU: Double, usageRateCUPerHour: Double, activeAssignments: Int, fetchedAt: Date
    public init(balanceCU: Double, usageRateCUPerHour: Double, activeAssignments: Int, fetchedAt: Date) {
        self.balanceCU = balanceCU; self.usageRateCUPerHour = usageRateCUPerHour
        self.activeAssignments = activeAssignments; self.fetchedAt = fetchedAt
    }
}

public enum ColabSessionOrigin: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case managedByHimalaya, externalBrowser, externalTerminal, unnamedExternal
}

public struct ColabServerSession: Sendable, Equatable, Hashable, Codable, Identifiable {
    public var id: String { endpoint }
    public let endpoint: String, sessionName: String?, accelerator: ColabAccelerator?, hardwareLabel: String
    public let isHighMem: Bool, origin: ColabSessionOrigin, estimatedCUPerHour: Double, ageMinutes: Int?, accountID: String
    public let runtimeRegion: ColabRuntimeRegion?

    public init(endpoint: String, sessionName: String?, accelerator: ColabAccelerator?, hardwareLabel: String, isHighMem: Bool, origin: ColabSessionOrigin, estimatedCUPerHour: Double, ageMinutes: Int?, accountID: String, runtimeRegion: ColabRuntimeRegion? = nil) {
        self.endpoint = endpoint; self.sessionName = sessionName; self.accelerator = accelerator; self.hardwareLabel = hardwareLabel
        self.isHighMem = isHighMem; self.origin = origin; self.estimatedCUPerHour = estimatedCUPerHour; self.ageMinutes = ageMinutes; self.accountID = accountID
        self.runtimeRegion = runtimeRegion
    }

    public var isExternal: Bool { origin != .managedByHimalaya }
    public var isUnnamed: Bool { sessionName == nil || origin == .unnamedExternal }
}

public enum ComputeRunOutcome: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case stoppedAndSaved, stoppedWithoutSaving, idleAutoStoppedAndSaved, idleAutoStoppedWithoutSaving
    case balanceFloorStopped, maxRunLimitStopped, sessionLost, cancelled
}

public struct ComputeRunHistoryEntry: Sendable, Equatable, Hashable, Codable, Identifiable {
    public let id: UUID, title: String, startedAt: Date, durationSeconds: Int, estimatedCostCU: Double
    public let outcome: ComputeRunOutcome, recipe: ComputeRecipe, draftSnapshot: ComputeDraftConfig
    public let wasExternalTakeover: Bool, externalEndpoint: String?

    public init(id: UUID = UUID(), title: String, startedAt: Date, durationSeconds: Int, estimatedCostCU: Double, outcome: ComputeRunOutcome, recipe: ComputeRecipe, draftSnapshot: ComputeDraftConfig, wasExternalTakeover: Bool = false, externalEndpoint: String? = nil) {
        self.id = id; self.title = title; self.startedAt = startedAt; self.durationSeconds = max(0, durationSeconds)
        self.estimatedCostCU = nonNegativeFinite(estimatedCostCU); self.outcome = outcome; self.recipe = recipe
        self.draftSnapshot = draftSnapshot; self.wasExternalTakeover = wasExternalTakeover; self.externalEndpoint = nonEmptyTrimmed(externalEndpoint)
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, startedAt, durationSeconds, estimatedCostCU, outcome, recipe, draftSnapshot, wasExternalTakeover, externalEndpoint
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try c.decode(UUID.self, forKey: .id), title: try c.decode(String.self, forKey: .title),
            startedAt: try c.decode(Date.self, forKey: .startedAt), durationSeconds: try c.decode(Int.self, forKey: .durationSeconds),
            estimatedCostCU: try c.decode(Double.self, forKey: .estimatedCostCU), outcome: try c.decode(ComputeRunOutcome.self, forKey: .outcome),
            recipe: try c.decode(ComputeRecipe.self, forKey: .recipe), draftSnapshot: try c.decode(ComputeDraftConfig.self, forKey: .draftSnapshot),
            wasExternalTakeover: try c.opt(.wasExternalTakeover, false), externalEndpoint: try c.decodeIfPresent(String.self, forKey: .externalEndpoint)
        )
    }

    public var canLoadIntoComposer: Bool { !wasExternalTakeover }
}

// MARK: - Config Center Check Items & Statuses

public enum ComputeConfigPane: String, Sendable, Equatable, Hashable, Codable, CaseIterable, Identifiable {
    case account, keysAndPublic, networkAndEnv, costGuards
    public var id: String { rawValue }
}

public enum ComputeCheckItemID: String, Sendable, Equatable, Hashable, Codable, CaseIterable, Identifiable {
    case account, hfToken, sshKey, proxy, cliToolchain, keyring
    public var id: String { rawValue }
    public var pane: ComputeConfigPane {
        switch self { case .account: .account; case .hfToken, .sshKey: .keysAndPublic; case .proxy, .cliToolchain, .keyring: .networkAndEnv }
    }
}

public enum ComputeCheckFailureKind: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case missing, expired, invalid, locked, notAdopted, offline, missingPySocks, rsaOnlyKey, unavailable, timeout
}

public enum ComputeCheckStatus: Sendable, Equatable, Hashable, Codable {
    case unchecked, checking, passed, failed(ComputeCheckFailureKind)
    public var isPassed: Bool { self == .passed }
    public var isChecking: Bool { self == .checking }
    public var isUnchecked: Bool { self == .unchecked }
    public var isFailed: Bool { if case .failed = self { true } else { false } }
    public var failureKind: ComputeCheckFailureKind? { if case .failed(let kind) = self { kind } else { nil } }
}

// MARK: - Two-Stage VRAM Estimator

public enum ComputeVRAMEstimationPhase: String, Sendable, Equatable, Hashable, Codable, CaseIterable { case preAllocationEstimate, measuredNvidiaSMI }

public struct ComputeVRAMBreakdown: Sendable, Equatable, Hashable, Codable {
    public let selectedQuantization: QuantizationPreset
    public let weightsGB: Double, kvCacheGB: Double, systemOverheadGB: Double, requiredGB: Double
    public let capacityGB: Double, freeGB: Double, overflowGB: Double
    public let fits: Bool, isConservativeWorstCase: Bool, phase: ComputeVRAMEstimationPhase, estimatedCUPerHour: Double

    public init(selectedQuantization: QuantizationPreset, weightsGB: Double, kvCacheGB: Double, systemOverheadGB: Double, requiredGB: Double, capacityGB: Double, freeGB: Double, overflowGB: Double, fits: Bool, isConservativeWorstCase: Bool, phase: ComputeVRAMEstimationPhase, estimatedCUPerHour: Double) {
        self.selectedQuantization = selectedQuantization; self.weightsGB = weightsGB; self.kvCacheGB = kvCacheGB
        self.systemOverheadGB = systemOverheadGB; self.requiredGB = requiredGB; self.capacityGB = capacityGB
        self.freeGB = freeGB; self.overflowGB = overflowGB; self.fits = fits
        self.isConservativeWorstCase = isConservativeWorstCase; self.phase = phase; self.estimatedCUPerHour = estimatedCUPerHour
    }
}

public enum ComputeModelFormatIncompatibility: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case missingGGUFForLLM
}

public enum ComputeVRAMEstimate: Sendable, Equatable, Hashable, Codable {
    case estimated(ComputeVRAMBreakdown)
    case unknown(capacityGB: Double, isConservativeWorstCase: Bool, phase: ComputeVRAMEstimationPhase, estimatedCUPerHour: Double)
    case incompatibleFormat(reason: ComputeModelFormatIncompatibility, capacityGB: Double, isConservativeWorstCase: Bool, phase: ComputeVRAMEstimationPhase, estimatedCUPerHour: Double)

    public var isUnknown: Bool { if case .unknown = self { true } else { false } }
    public var isIncompatibleFormat: Bool { if case .incompatibleFormat = self { true } else { false } }
    public var incompatibilityReason: ComputeModelFormatIncompatibility? {
        if case .incompatibleFormat(let reason, _, _, _, _) = self { return reason }
        return nil
    }
    public var breakdown: ComputeVRAMBreakdown? { if case .estimated(let v) = self { v } else { nil } }
    public var capacityGB: Double {
        switch self {
        case .estimated(let b): b.capacityGB
        case .unknown(let c, _, _, _): c
        case .incompatibleFormat(_, let c, _, _, _): c
        }
    }
    public var isConservativeWorstCase: Bool {
        switch self {
        case .estimated(let b): b.isConservativeWorstCase
        case .unknown(_, let c, _, _): c
        case .incompatibleFormat(_, _, let c, _, _): c
        }
    }
    public var phase: ComputeVRAMEstimationPhase {
        switch self {
        case .estimated(let b): b.phase
        case .unknown(_, _, let p, _): p
        case .incompatibleFormat(_, _, _, let p, _): p
        }
    }
    public var estimatedCUPerHour: Double {
        switch self {
        case .estimated(let b): b.estimatedCUPerHour
        case .unknown(_, _, _, let r): r
        case .incompatibleFormat(_, _, _, _, let r): r
        }
    }
}

public enum ComputeVRAMEstimator {
    public static let baseSystemOverheadGiB: Double = 1.2
    public static let weightsOverheadRatio: Double = 0.03
    public static let systemOverheadGB: Double = baseSystemOverheadGiB
    public static let autoQuantSafetyHeadroomRatio: Double = 0.96
    public static let minimumDynamicKVCacheGiB: Double = 0.1

    /// Unified CUDA / runtime overhead formula: `roundTenth(1.2 + 0.03 * weightsGiB)`.
    public static func systemOverheadGiB(forWeightsGiB weightsGiB: Double) -> Double {
        let w = weightsGiB.isFinite ? max(0.0, weightsGiB) : 0.0
        return roundTenth(baseSystemOverheadGiB + weightsOverheadRatio * w)
    }

    /// Single-source total VRAM budget formula shared between host preflight and remote runner:
    /// `weightsGiB + kvCacheGiB + roundTenth(1.2 + 0.03 * weightsGiB)`.
    public static func totalRequiredVRAMGiB(weightsGiB: Double, kvCacheGiB: Double) -> Double {
        let w = weightsGiB.isFinite ? max(0.0, weightsGiB) : 0.0
        let kv = kvCacheGiB.isFinite ? max(0.0, kvCacheGiB) : 0.0
        return roundTenth(w + kv + systemOverheadGiB(forWeightsGiB: w))
    }

    /// Inverse weight budget (in GiB) for a target capacity, KV cache, and headroom ratio.
    /// Keeps remote `.auto` quantization selection aligned with host `ComputeVRAMEstimator`.
    public static func maxWeightsBudgetGiB(
        capacityGiB: Double,
        kvCacheGiB: Double,
        headroomRatio: Double = autoQuantSafetyHeadroomRatio
    ) -> Double {
        guard capacityGiB.isFinite, capacityGiB > 0 else { return 0.0 }
        let kv = kvCacheGiB.isFinite ? max(0.0, kvCacheGiB) : 0.0
        let ratio = headroomRatio.isFinite ? min(1.0, max(0.1, headroomRatio)) : autoQuantSafetyHeadroomRatio
        let remaining = (capacityGiB * ratio) - kv - baseSystemOverheadGiB
        guard remaining > 0 else { return 0.0 }
        return roundTenth(remaining / (1.0 + weightsOverheadRatio))
    }

    /// Conservative KV / activation workspace fallback when `kvBytesPerToken` and `kvCacheGB` are both unavailable.
    public static func fallbackKVCacheGiB(recipe: ComputeRecipe, weightsGiB: Double, contextWindow: Int) -> Double {
        let w = weightsGiB.isFinite ? max(0.0, weightsGiB) : 0.0
        switch recipe {
        case .comfyui:
            return max(2.0, roundTenth(w * 0.25))
        case .notebook:
            return max(0.5, roundTenth(w * 0.25))
        case .llm:
            let ctx = max(4_096, contextWindow)
            let ctxRatio = Double(ctx) / 32_768.0
            let base32K: Double = w < 3.0 ? max(0.5, w * 0.4) : min(6.0, max(2.0, w * 0.22))
            return max(0.5, roundTenth(base32K * ctxRatio))
        }
    }

    private static func resolveEffectiveContext(
        config: ComputeDraftConfig,
        model: ComputeModelSpec,
        actualMeasuredVRAMGB: Double?,
        actualContextWindow: Int?
    ) -> (effectiveContext: Int, hasExplicitOverride: Bool) {
        if let actual = actualContextWindow, actual > 0 {
            return (actual, true)
        }
        if let extra = config.extraLlamaContextOverride {
            if extra > 0 {
                return (extra, true)
            }
            if extra == 0 {
                let fallback = CodingAgentEndpointDescriptor.recommendedContextWindow(
                    measuredVRAMGB: actualMeasuredVRAMGB,
                    accelerator: config.accelerator
                )
                return (model.maxContextTokens ?? fallback, true)
            }
        }
        if let fixed = config.contextLength.tokenCount {
            let eff = model.maxContextTokens.map { min($0, fixed) } ?? fixed
            return (eff, true)
        }
        let autoCtx = CodingAgentEndpointDescriptor.recommendedContextWindow(
            measuredVRAMGB: actualMeasuredVRAMGB,
            accelerator: config.accelerator
        )
        let eff = model.maxContextTokens.map { min($0, autoCtx) } ?? autoCtx
        return (eff, false)
    }

    private static func resolveKVCacheGiB(
        model: ComputeModelSpec,
        recipe: ComputeRecipe,
        weightsGiB: Double,
        effectiveContext: Int,
        hasExplicitContextOverride: Bool
    ) -> Double? {
        // Explicit corrupted non-finite / negative metadata MUST still fail closed to `.unknown`.
        if let explicitKV = model.kvCacheGB, (!explicitKV.isFinite || explicitKV < 0) { return nil }
        if let bytesPerToken = model.kvBytesPerToken, (!bytesPerToken.isFinite || bytesPerToken <= 0) { return nil }

        if let bytesPerToken = model.kvBytesPerToken {
            let computed = (bytesPerToken * Double(effectiveContext)) / 1_073_741_824.0
            guard computed.isFinite else { return nil }
            return max(minimumDynamicKVCacheGiB, roundTenth(computed))
        }
        if let explicitKV = model.kvCacheGB {
            if recipe == .llm && hasExplicitContextOverride {
                let scaled = explicitKV * (Double(max(4_096, effectiveContext)) / 65_536.0)
                guard scaled.isFinite else { return nil }
                return max(minimumDynamicKVCacheGiB, roundTenth(scaled))
            }
            return roundTenth(explicitKV)
        }
        return fallbackKVCacheGiB(recipe: recipe, weightsGiB: weightsGiB, contextWindow: effectiveContext)
    }

    public static func estimate(
        config: ComputeDraftConfig,
        model: ComputeModelSpec?,
        actualMeasuredVRAMGB: Double? = nil,
        actualContextWindow: Int? = nil
    ) -> ComputeVRAMEstimate {
        let rate = config.accelerator.estimatedCUPerHour
        let (phase, isConservative, capacityGB): (ComputeVRAMEstimationPhase, Bool, Double) = {
            if let measured = actualMeasuredVRAMGB, measured.isFinite, measured > 0 { return (.measuredNvidiaSMI, false, roundTenth(measured)) }
            let conservative = config.accelerator.supports80GBStrictFilter && !config.effectiveRequire80GB
            return (.preAllocationEstimate, conservative, conservative ? config.accelerator.conservativeUsableVRAMGiB : config.accelerator.usableVRAMGiB)
        }()
        let unknown = ComputeVRAMEstimate.unknown(capacityGB: capacityGB, isConservativeWorstCase: isConservative, phase: phase, estimatedCUPerHour: rate)

        guard let model, model.recipe == config.recipe else { return unknown }
        if model.isIncompatibleLLMFormat {
            return .incompatibleFormat(reason: .missingGGUFForLLM, capacityGB: capacityGB, isConservativeWorstCase: isConservative, phase: phase, estimatedCUPerHour: rate)
        }
        let ctxResolution = resolveEffectiveContext(
            config: config,
            model: model,
            actualMeasuredVRAMGB: actualMeasuredVRAMGB,
            actualContextWindow: actualContextWindow
        )
        let mmprojGB: Double = (config.recipe == .llm)
            ? (model.mmprojWeightGB.flatMap { ($0.isFinite && $0 > 0) ? roundTenth($0) : nil } ?? 0.0)
            : 0.0

        // Multi-tier `.auto` candidate ladder (aligned with Python `_pick_gguf_files` `auto_quant_priority` + multi-stem sizes + `mmproj`).
        if config.recipe == .llm && config.quantization == .auto,
           let autoCands = model.autoWeightCandidatesGB?.filter({ $0.isFinite && $0 > 0 }),
           !autoCands.isEmpty
        {
            var chosenWeight: Double?
            var chosenKV: Double?
            for w in autoCands {
                guard let kv = resolveKVCacheGiB(
                    model: model, recipe: .llm, weightsGiB: w,
                    effectiveContext: ctxResolution.effectiveContext,
                    hasExplicitContextOverride: ctxResolution.hasExplicitOverride
                ) else { return unknown }
                let totalW = roundTenth(w + mmprojGB)
                if totalRequiredVRAMGiB(weightsGiB: totalW, kvCacheGiB: kv) <= capacityGB * autoQuantSafetyHeadroomRatio {
                    chosenWeight = w
                    chosenKV = kv
                    break
                }
            }
            let selectedBaseWeight: Double
            let kvCacheGB: Double
            if let w = chosenWeight, let kv = chosenKV {
                selectedBaseWeight = w
                kvCacheGB = kv
            } else {
                guard let smallest = autoCands.min(),
                      let kv = resolveKVCacheGiB(
                          model: model, recipe: .llm, weightsGiB: smallest,
                          effectiveContext: ctxResolution.effectiveContext,
                          hasExplicitContextOverride: ctxResolution.hasExplicitOverride
                      )
                else { return unknown }
                selectedBaseWeight = smallest
                kvCacheGB = kv
            }
            let effectiveWeightsGB = roundTenth(selectedBaseWeight + mmprojGB)
            let overheadGB = systemOverheadGiB(forWeightsGiB: effectiveWeightsGB)
            let requiredGB = totalRequiredVRAMGiB(weightsGiB: effectiveWeightsGB, kvCacheGiB: kvCacheGB)
            guard requiredGB.isFinite else { return unknown }
            let selectedQuant: QuantizationPreset = {
                if let weightsByQuant = model.weightsGBByQuant {
                    for preset in QuantizationPreset.concretePresets {
                        if let pw = weightsByQuant[preset], abs(pw - selectedBaseWeight) < 0.05 { return preset }
                    }
                    if let w8 = weightsByQuant[.q8_0], selectedBaseWeight >= w8 { return .q8_0 }
                    if let w6 = weightsByQuant[.q6_K], selectedBaseWeight >= w6 { return .q6_K }
                }
                return .q4_K_M
            }()
            let fits = requiredGB <= capacityGB
            return .estimated(ComputeVRAMBreakdown(
                selectedQuantization: selectedQuant, weightsGB: effectiveWeightsGB, kvCacheGB: roundTenth(kvCacheGB),
                systemOverheadGB: overheadGB, requiredGB: requiredGB, capacityGB: capacityGB,
                freeGB: fits ? roundTenth(max(0.0, capacityGB - requiredGB)) : 0.0,
                overflowGB: fits ? 0.0 : roundTenth(max(0.0, requiredGB - capacityGB)),
                fits: fits, isConservativeWorstCase: isConservative, phase: phase, estimatedCUPerHour: rate
            ))
        }

        guard let weightsByQuant = model.weightsGBByQuant else { return unknown }
        let available = QuantizationPreset.concretePresets.filter { weightsByQuant[$0].map { $0.isFinite && $0 > 0 } ?? false }
        guard !available.isEmpty else { return unknown }

        let selectedQuant: QuantizationPreset
        if config.recipe != .llm || config.quantization == .auto {
            var chosen: QuantizationPreset?
            for preset in available {
                guard let w = weightsByQuant[preset], w.isFinite, w > 0 else { continue }
                guard let kv = resolveKVCacheGiB(
                    model: model, recipe: config.recipe, weightsGiB: w,
                    effectiveContext: ctxResolution.effectiveContext,
                    hasExplicitContextOverride: ctxResolution.hasExplicitOverride
                ) else { return unknown }
                if totalRequiredVRAMGiB(weightsGiB: roundTenth(w + mmprojGB), kvCacheGiB: kv) <= capacityGB * autoQuantSafetyHeadroomRatio {
                    chosen = preset
                    break
                }
            }
            selectedQuant = chosen ?? available.last!
        } else {
            selectedQuant = config.quantization
        }

        guard let rawWeightsGB = weightsByQuant[selectedQuant], rawWeightsGB.isFinite, rawWeightsGB > 0 else { return unknown }
        guard let kvCacheGB = resolveKVCacheGiB(
            model: model, recipe: config.recipe, weightsGiB: rawWeightsGB,
            effectiveContext: ctxResolution.effectiveContext,
            hasExplicitContextOverride: ctxResolution.hasExplicitOverride
        ) else { return unknown }
        let weightsGB = roundTenth(rawWeightsGB + mmprojGB)
        let overheadGB = systemOverheadGiB(forWeightsGiB: weightsGB)
        let requiredGB = totalRequiredVRAMGiB(weightsGiB: weightsGB, kvCacheGiB: kvCacheGB)
        guard requiredGB.isFinite else { return unknown }

        let fits = requiredGB <= capacityGB
        return .estimated(ComputeVRAMBreakdown(
            selectedQuantization: selectedQuant, weightsGB: weightsGB, kvCacheGB: roundTenth(kvCacheGB),
            systemOverheadGB: overheadGB, requiredGB: requiredGB, capacityGB: capacityGB,
            freeGB: fits ? roundTenth(max(0.0, capacityGB - requiredGB)) : 0.0,
            overflowGB: fits ? 0.0 : roundTenth(max(0.0, requiredGB - capacityGB)),
            fits: fits, isConservativeWorstCase: isConservative, phase: phase, estimatedCUPerHour: rate
        ))
    }

    public static func suggestedQuantizationFix(
        config: ComputeDraftConfig,
        model: ComputeModelSpec?,
        actualMeasuredVRAMGB: Double? = nil,
        actualContextWindow: Int? = nil
    ) -> QuantizationPreset? {
        guard config.recipe == .llm, let model, model.recipe == config.recipe, !model.isIncompatibleLLMFormat,
              let weightsByQuant = model.weightsGBByQuant else { return nil }
        let cap = estimate(config: config, model: model, actualMeasuredVRAMGB: actualMeasuredVRAMGB, actualContextWindow: actualContextWindow).capacityGB
        let ctxResolution = resolveEffectiveContext(
            config: config,
            model: model,
            actualMeasuredVRAMGB: actualMeasuredVRAMGB,
            actualContextWindow: actualContextWindow
        )
        let mmprojGB = model.mmprojWeightGB.flatMap { ($0.isFinite && $0 > 0) ? roundTenth($0) : nil } ?? 0.0
        return QuantizationPreset.concretePresets.first { preset in
            guard preset != config.quantization, let w = weightsByQuant[preset], w.isFinite, w > 0 else { return false }
            guard let kv = resolveKVCacheGiB(
                model: model, recipe: config.recipe, weightsGiB: w,
                effectiveContext: ctxResolution.effectiveContext,
                hasExplicitContextOverride: ctxResolution.hasExplicitOverride
            ) else { return false }
            return totalRequiredVRAMGiB(weightsGiB: roundTenth(w + mmprojGB), kvCacheGiB: kv) <= cap
        }
    }

    private static func roundTenth(_ value: Double) -> Double { (value * 10.0).rounded() / 10.0 }
}

// MARK: - In-Place Model Hot-Swap Target & Planner

public struct ComputeModelSwapTarget: Sendable, Equatable, Hashable, Codable {
    public let recipe: ComputeRecipe, modelID: String, customModelRepoID: String?, quantization: QuantizationPreset
    public let contextLength: ComputeContextLengthOption, displayName: String

    public init(
        recipe: ComputeRecipe,
        modelID: String,
        customModelRepoID: String? = nil,
        quantization: QuantizationPreset = .auto,
        contextLength: ComputeContextLengthOption = .auto,
        displayName: String = ""
    ) {
        let trimmedID = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedCustom = nonEmptyTrimmed(customModelRepoID).map { CanonicalHFRepoID.normalize($0) ?? $0 }
        self.recipe = recipe; self.modelID = trimmedID; self.customModelRepoID = normalizedCustom
        self.quantization = quantization; self.contextLength = contextLength
        self.displayName = nonEmptyTrimmed(displayName)
            ?? normalizedCustom.map { ComputeCustomModelEntry.defaultDisplayName(for: $0) }
            ?? ComputeModelCatalog.model(id: trimmedID)?.displayName
            ?? trimmedID
    }

    private enum CodingKeys: String, CodingKey { case recipe, modelID, customModelRepoID, quantization, contextLength, displayName }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let recipe = try c.decode(ComputeRecipe.self, forKey: .recipe)
        self.init(
            recipe: recipe,
            modelID: try c.opt(.modelID, recipe.defaultModelID),
            customModelRepoID: try c.decodeIfPresent(String.self, forKey: .customModelRepoID),
            quantization: try c.opt(.quantization, .auto),
            contextLength: try c.opt(.contextLength, .auto),
            displayName: try c.opt(.displayName, "")
        )
    }

    public static func fromConfig(_ config: ComputeDraftConfig, displayName: String? = nil) -> ComputeModelSwapTarget {
        ComputeModelSwapTarget(
            recipe: config.recipe,
            modelID: config.modelID,
            customModelRepoID: config.customModelRepoID,
            quantization: config.quantization,
            contextLength: config.effectiveContextLengthPreset,
            displayName: displayName ?? ""
        )
    }

    public func applying(to base: ComputeDraftConfig) -> ComputeDraftConfig {
        var updated = base
        if let customModelRepoID {
            updated.customModelRepoID = customModelRepoID
            if !modelID.isEmpty { updated.modelID = modelID }
        } else { updated.modelID = modelID; updated.customModelRepoID = nil }
        updated.quantization = quantization
        if recipe == .llm {
            if contextLength != base.effectiveContextLengthPreset || contextLength != base.contextLength {
                updated.extraLlamaArgs = ColabLlamaArgsSanitizer.removingContextSizeFlags(from: updated.extraLlamaArgs)
            }
            updated.contextLength = contextLength
        }
        return updated
    }

    public func matches(_ config: ComputeDraftConfig) -> Bool {
        guard recipe == config.recipe else { return false }
        let configCustom = nonEmptyTrimmed(config.customModelRepoID)
        if let selfCustom = customModelRepoID, let cfgCustom = configCustom {
            let lhsKey = CanonicalHFRepoID.cacheKey(selfCustom) ?? selfCustom.lowercased()
            let rhsKey = CanonicalHFRepoID.cacheKey(cfgCustom) ?? cfgCustom.lowercased()
            guard lhsKey == rhsKey else { return false }
        } else if customModelRepoID != nil || configCustom != nil {
            return false
        } else {
            guard modelID == config.modelID.trimmingCharacters(in: .whitespacesAndNewlines) else { return false }
        }
        guard recipe == .llm else { return true }
        return quantization == config.quantization && contextLength == config.effectiveContextLengthPreset
    }
}

public enum ComputeModelSwapVRAMVerdict: Sendable, Equatable, Hashable {
    case unsupportedRecipe(ComputeRecipe), recipeMismatch(active: ComputeRecipe, target: ComputeRecipe), sameAsCurrent
    case missingHFToken(modelName: String), incompatibleModelFormat(ComputeModelFormatIncompatibility, ComputeVRAMEstimate)
    case vramOverflow(ComputeVRAMEstimate), requiresUnknownVRAMConfirmation(ComputeVRAMEstimate)
    case allowedWithTightWarning(ComputeVRAMEstimate), allowed(ComputeVRAMEstimate)

    public var isAllowed: Bool { switch self { case .allowed, .allowedWithTightWarning: true; default: false } }
    public var isHardBlocked: Bool { switch self { case .unsupportedRecipe, .recipeMismatch, .sameAsCurrent, .missingHFToken, .incompatibleModelFormat, .vramOverflow: true; default: false } }
    public var requiresConfirmation: Bool { if case .requiresUnknownVRAMConfirmation = self { true } else { false } }
    public var isTightWarning: Bool { if case .allowedWithTightWarning = self { true } else { false } }
    public var estimate: ComputeVRAMEstimate? {
        switch self { case .incompatibleModelFormat(_, let e), .vramOverflow(let e), .requiresUnknownVRAMConfirmation(let e), .allowedWithTightWarning(let e), .allowed(let e): e; default: nil }
    }
}

public enum ComputeModelSwapPlanner: Sendable {
    public static let tightUsageThresholdRatio: Double = 0.88

    public static func evaluate(
        target: ComputeModelSwapTarget, activeConfig: ComputeDraftConfig, activeMeasuredVRAMGB: Double?,
        hasHFToken: Bool, confirmedUnknownVRAM: Bool = false, targetModelSpec: ComputeModelSpec? = nil, activeAccelerator: ColabAccelerator? = nil,
        allowReloadCurrent: Bool = false
    ) -> ComputeModelSwapVRAMVerdict {
        guard activeConfig.recipe.supportsModelHotSwap else { return .unsupportedRecipe(activeConfig.recipe) }
        guard target.recipe == activeConfig.recipe else { return .recipeMismatch(active: activeConfig.recipe, target: target.recipe) }
        if !allowReloadCurrent && target.matches(activeConfig) { return .sameAsCurrent }

        let resolvedSpec: ComputeModelSpec? = (targetModelSpec?.recipe == target.recipe ? targetModelSpec : nil)
            ?? (target.customModelRepoID == nil ? ComputeModelCatalog.model(id: target.modelID).flatMap { $0.recipe == target.recipe ? $0 : nil } : nil)
        if let spec = resolvedSpec, spec.requiresHFToken && !hasHFToken { return .missingHFToken(modelName: spec.displayName) }

        var candidate = target.applying(to: activeConfig)
        if let activeAccelerator {
            candidate.accelerator = activeAccelerator
            if !activeAccelerator.supports80GBStrictFilter { candidate.require80GB = false }
        }
        let estimate = ComputeVRAMEstimator.estimate(config: candidate, model: resolvedSpec, actualMeasuredVRAMGB: activeMeasuredVRAMGB)
        switch estimate {
        case .incompatibleFormat(let reason, _, _, _, _):
            return .incompatibleModelFormat(reason, estimate)
        case .unknown: return confirmedUnknownVRAM ? .allowed(estimate) : .requiresUnknownVRAMConfirmation(estimate)
        case .estimated(let b):
            if !b.fits { return .vramOverflow(estimate) }
            return (b.capacityGB > 0 && b.requiredGB >= b.capacityGB * tightUsageThresholdRatio) ? .allowedWithTightWarning(estimate) : .allowed(estimate)
        }
    }
}

// MARK: - Fail-Closed Launch Gate

public enum ComputeSSHKeyStatus: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case ed25519Ready, ecdsaReady, rsaOnly, missing
    public var isSupportedByColab: Bool { self == .ed25519Ready || self == .ecdsaReady }
}

public enum ComputeBlockReason: Sendable, Equatable, Hashable, Codable {
    case networkOffline, toolchainBusy, socks5MissingPySocks, cliToolchainUnavailable, keyringLocked, noActiveAccount, accountExpired
    case sshKeyUnsupported(ComputeSSHKeyStatus), missingHFToken(modelName: String), invalidPort(ComputePortValidationError)
    case incompatibleModelFormat(ComputeModelFormatIncompatibility)
    case balanceUnknown(floorCU: Double), balanceBelowFloor(balanceCU: Double, floorCU: Double)
    case insufficientVRAM(requiredGB: Double, capacityGB: Double, suggestedQuant: QuantizationPreset?, canLock80GB: Bool, canUpgradeToA100: Bool)

    public var canUpgradeToG4: Bool {
        guard case .insufficientVRAM(let req, let cap, _, _, _) = self, req.isFinite, cap.isFinite else { return false }
        return cap < ColabAccelerator.g4.usableVRAMGiB && req <= ColabAccelerator.g4.usableVRAMGiB
    }

    public var recommendedUpgradeAccelerator: ColabAccelerator? {
        guard case .insufficientVRAM(let req, let cap, _, let lock80, let upA100) = self, req.isFinite, cap.isFinite else { return nil }
        if lock80 || upA100 { return .a100 }
        return (cap < ColabAccelerator.g4.usableVRAMGiB && req <= ColabAccelerator.g4.usableVRAMGiB) ? .g4 : nil
    }
}

public enum ComputeLaunchGateVerdict: Sendable, Equatable, Hashable, Codable {
    case ready(estimatedCUPerHour: Double, estimatedRunnableSeconds: Int?)
    case requiresUnknownVRAMConfirmation(estimatedCUPerHour: Double, estimatedRunnableSeconds: Int?)
    case blocked(ComputeBlockReason)

    public var isBlocked: Bool { if case .blocked = self { true } else { false } }
    public var requiresConfirmation: Bool { if case .requiresUnknownVRAMConfirmation = self { true } else { false } }
    public var blockReason: ComputeBlockReason? { if case .blocked(let r) = self { r } else { nil } }
}

public struct ComputeGateInput: Sendable, Equatable, Hashable {
    public let config: ComputeDraftConfig, model: ComputeModelSpec?, guards: ComputeGuardsConfig, activeAccount: ComputeAccountSummary?
    public let isNetworkOnline: Bool, requiresPySocksForProxy: Bool, hasPySocks: Bool, isCLIToolchainAvailable: Bool
    public let isKeyringUnlocked: Bool, sshKeyStatus: ComputeSSHKeyStatus, hasHFToken: Bool, isToolchainMutationInProgress: Bool

    public init(config: ComputeDraftConfig, model: ComputeModelSpec?, guards: ComputeGuardsConfig, activeAccount: ComputeAccountSummary?, isNetworkOnline: Bool, requiresPySocksForProxy: Bool = false, hasPySocks: Bool = true, isCLIToolchainAvailable: Bool = true, isKeyringUnlocked: Bool, sshKeyStatus: ComputeSSHKeyStatus, hasHFToken: Bool, isToolchainMutationInProgress: Bool = false) {
        self.isToolchainMutationInProgress = isToolchainMutationInProgress
        self.config = config; self.model = model; self.guards = guards; self.activeAccount = activeAccount
        self.isNetworkOnline = isNetworkOnline; self.requiresPySocksForProxy = requiresPySocksForProxy
        self.hasPySocks = hasPySocks; self.isCLIToolchainAvailable = isCLIToolchainAvailable
        self.isKeyringUnlocked = isKeyringUnlocked; self.sshKeyStatus = sshKeyStatus; self.hasHFToken = hasHFToken
    }
}

public enum ComputeLaunchGateEvaluator {
    public static func recommendedUpgradeAccelerator(for requiredGB: Double, current: ColabAccelerator, require80GB: Bool) -> ColabAccelerator? {
        guard requiredGB.isFinite, requiredGB > 0 else { return nil }
        let curCap = (current == .a100 && !require80GB) ? current.conservativeUsableVRAMGiB : current.usableVRAMGiB
        if current == .a100 && !require80GB && requiredGB <= ColabAccelerator.a100.usableVRAMGiB { return .a100 }
        return [ColabAccelerator.l4, .a100, .g4].first { $0.usableVRAMGiB > curCap && requiredGB <= $0.usableVRAMGiB }
    }

    public static func evaluate(_ input: ComputeGateInput) -> ComputeLaunchGateVerdict {
        if !input.isNetworkOnline { return .blocked(.networkOffline) }
        if input.isToolchainMutationInProgress { return .blocked(.toolchainBusy) }
        if !input.isCLIToolchainAvailable { return .blocked(.cliToolchainUnavailable) }
        if input.requiresPySocksForProxy && !input.hasPySocks { return .blocked(.socks5MissingPySocks) }
        if !input.isKeyringUnlocked { return .blocked(.keyringLocked) }
        guard let account = input.activeAccount else { return .blocked(.noActiveAccount) }
        if account.isExpired { return .blocked(.accountExpired) }
        if !input.sshKeyStatus.isSupportedByColab { return .blocked(.sshKeyUnsupported(input.sshKeyStatus)) }

        let matchingModel = input.model.flatMap { $0.recipe == input.config.recipe ? $0 : nil }
        if let model = matchingModel, model.requiresHFToken && !input.hasHFToken { return .blocked(.missingHFToken(modelName: model.displayName)) }
        if let portError = input.config.portValidationError { return .blocked(.invalidPort(portError)) }

        let floorCU = nonNegativeFinite(input.guards.balanceFloorCU)
        if floorCU > 0.0 {
            if let balance = account.lastKnownBalanceCU {
                if !balance.isFinite { return .blocked(.balanceBelowFloor(balanceCU: 0.0, floorCU: floorCU)) }
                if balance <= floorCU { return .blocked(.balanceBelowFloor(balanceCU: balance, floorCU: floorCU)) }
            } else {
                return .blocked(.balanceUnknown(floorCU: floorCU))
            }
        }

        let estimate = ComputeVRAMEstimator.estimate(config: input.config, model: matchingModel)
        let rate = estimate.estimatedCUPerHour
        let runnableSeconds: Int? = account.lastKnownBalanceCU.flatMap { bal in
            guard bal.isFinite, rate.isFinite, rate > 0 else { return nil }
            let raw = (max(0.0, bal - floorCU) / rate) * 3600.0
            return (!raw.isFinite || raw >= Double(Int.max)) ? Int.max : max(0, Int(raw))
        }

        switch estimate {
        case .incompatibleFormat(let reason, _, _, _, _):
            return .blocked(.incompatibleModelFormat(reason))
        case .unknown:
            return .requiresUnknownVRAMConfirmation(estimatedCUPerHour: rate, estimatedRunnableSeconds: runnableSeconds)
        case .estimated(let b):
            if !b.fits {
                let lock80 = input.config.accelerator == .a100 && !input.config.effectiveRequire80GB && b.requiredGB <= ColabAccelerator.a100.usableVRAMGiB
                let upA100 = !lock80 && input.config.accelerator.usableVRAMGiB < ColabAccelerator.a100.usableVRAMGiB && b.requiredGB <= ColabAccelerator.a100.usableVRAMGiB
                return .blocked(.insufficientVRAM(requiredGB: b.requiredGB, capacityGB: b.capacityGB, suggestedQuant: ComputeVRAMEstimator.suggestedQuantizationFix(config: input.config, model: matchingModel), canLock80GB: lock80, canUpgradeToA100: upA100))
            }
            return .ready(estimatedCUPerHour: rate, estimatedRunnableSeconds: runnableSeconds)
        }
    }
}

// MARK: - Cross-Layer Backend Service Protocol & Transfer Types

public struct ComputeToolchainReport: Sendable, Equatable, Hashable, Codable {
    public let colabExecutablePath: String?, cliPythonPath: String?, colabVersion: String?, hasPySocks: Bool
    public let cloudflaredPath: String?, sshKeyStatus: ComputeSSHKeyStatus, isKeyringAvailable: Bool
    public let missingBridgeSymbols: [String], installSource: ColabToolchainInstallSource, isKeyringTimedOut: Bool
    public let uvExecutablePath: String?, uvVersion: String?, compatibility: ColabToolchainCompatibility

    /// `compatibility == nil` derives it deterministically from the other fields (PySocks is not required in that case;
    /// callers that know the route pass an explicit value such as `.missingPySocks`).
    public init(colabExecutablePath: String?, cliPythonPath: String?, colabVersion: String?, hasPySocks: Bool, cloudflaredPath: String?, sshKeyStatus: ComputeSSHKeyStatus, isKeyringAvailable: Bool, missingBridgeSymbols: [String] = [], installSource: ColabToolchainInstallSource = .unknown, isKeyringTimedOut: Bool = false, uvExecutablePath: String? = nil, uvVersion: String? = nil, compatibility: ColabToolchainCompatibility? = nil) {
        self.colabExecutablePath = colabExecutablePath; self.cliPythonPath = cliPythonPath; self.colabVersion = colabVersion
        self.hasPySocks = hasPySocks; self.cloudflaredPath = cloudflaredPath; self.sshKeyStatus = sshKeyStatus; self.isKeyringAvailable = isKeyringAvailable
        self.missingBridgeSymbols = missingBridgeSymbols; self.installSource = installSource; self.isKeyringTimedOut = isKeyringTimedOut
        self.uvExecutablePath = uvExecutablePath; self.uvVersion = uvVersion
        self.compatibility = compatibility ?? .evaluate(hasExecutable: colabExecutablePath != nil, hasPython: cliPythonPath != nil, version: colabVersion, missingSymbols: missingBridgeSymbols, hasPySocks: hasPySocks, requiresPySocks: false)
    }
    /// Fail-closed: missing bridge symbols or an incompatible version never count as ready.
    public var isColabCLIReady: Bool { colabExecutablePath != nil && cliPythonPath != nil && missingBridgeSymbols.isEmpty && !compatibility.isIncompatible }
}

public struct ComputeOAuthBeginResult: Sendable, Equatable, Hashable {
    public let authorizationURL: URL, sessionToken: String
    public init(authorizationURL: URL, sessionToken: String) { self.authorizationURL = authorizationURL; self.sessionToken = sessionToken }
}

public struct ComputeAllocationRequest: Sendable, Equatable, Hashable, Codable {
    public let accountID: String, sessionName: String, accelerator: ColabAccelerator
    public let requestHighMem: Bool, require80GB: Bool, requiresBlockingVRAMProbe: Bool

    public init(accountID: String, sessionName: String, accelerator: ColabAccelerator, requestHighMem: Bool, require80GB: Bool, requiresBlockingVRAMProbe: Bool? = nil) {
        self.accountID = accountID; self.sessionName = sessionName; self.accelerator = accelerator
        self.requestHighMem = accelerator.effectiveHighMemFlag(requested: requestHighMem)
        let strict80 = accelerator.supports80GBStrictFilter && require80GB
        self.require80GB = strict80; self.requiresBlockingVRAMProbe = requiresBlockingVRAMProbe ?? strict80
    }

    private enum CodingKeys: String, CodingKey { case accountID, sessionName, accelerator, requestHighMem, require80GB, requiresBlockingVRAMProbe }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(accountID: try c.decode(String.self, forKey: .accountID), sessionName: try c.decode(String.self, forKey: .sessionName), accelerator: try c.decode(ColabAccelerator.self, forKey: .accelerator), requestHighMem: try c.opt(.requestHighMem, false), require80GB: try c.opt(.require80GB, false), requiresBlockingVRAMProbe: try c.decodeIfPresent(Bool.self, forKey: .requiresBlockingVRAMProbe))
    }
}

public struct ComputeAllocationResult: Sendable, Equatable, Hashable, Codable {
    public let endpoint: String, sessionName: String, accelerator: ColabAccelerator, measuredVRAMGB: Double, isHighMem: Bool
    public let runtimeRegion: ColabRuntimeRegion?
    public init(endpoint: String, sessionName: String, accelerator: ColabAccelerator, measuredVRAMGB: Double, isHighMem: Bool, runtimeRegion: ColabRuntimeRegion? = nil) {
        self.endpoint = endpoint; self.sessionName = sessionName; self.accelerator = accelerator; self.measuredVRAMGB = measuredVRAMGB; self.isHighMem = isHighMem
        self.runtimeRegion = runtimeRegion
    }
}

public struct ComputeDriveMountChallenge: Sendable, Equatable, Hashable {
    public let authorizationURL: URL?, expiresAt: Date
    public let completedImmediately: Bool
    public let immediateResult: ComputeDriveMountResult?

    public init(
        authorizationURL: URL?,
        expiresAt: Date,
        completedImmediately: Bool = false,
        immediateResult: ComputeDriveMountResult? = nil
    ) {
        self.authorizationURL = authorizationURL
        self.expiresAt = expiresAt
        self.completedImmediately = completedImmediately
        self.immediateResult = immediateResult
    }
}

public struct ComputeDriveMountResult: Sendable, Equatable, Hashable, Codable {
    public let isMounted: Bool, mountPoint: String?, verifiedViaProcMounts: Bool, hasMyDriveDirectory: Bool

    public init(isMounted: Bool, mountPoint: String?, verifiedViaProcMounts: Bool, hasMyDriveDirectory: Bool) {
        self.isMounted = isMounted && verifiedViaProcMounts && hasMyDriveDirectory
        self.mountPoint = self.isMounted ? mountPoint : nil
        self.verifiedViaProcMounts = verifiedViaProcMounts; self.hasMyDriveDirectory = hasMyDriveDirectory
    }

    private enum CodingKeys: String, CodingKey { case isMounted, mountPoint, verifiedViaProcMounts, hasMyDriveDirectory }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(isMounted: try c.decode(Bool.self, forKey: .isMounted), mountPoint: try c.decodeIfPresent(String.self, forKey: .mountPoint), verifiedViaProcMounts: try c.decode(Bool.self, forKey: .verifiedViaProcMounts), hasMyDriveDirectory: try c.decode(Bool.self, forKey: .hasMyDriveDirectory))
    }
}

public enum ComputeWorkloadStage: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case installingWatchdog, pullingModel, startingServer, healthChecking
}

public struct ComputeWorkloadProgress: Sendable, Equatable, Hashable, Codable {
    public let stage: ComputeWorkloadStage, fractionCompleted: Double
    public let downloadedGB: Double?, totalGB: Double?, measuredVRAMGB: Double?, oldServerStopped: Bool

    public init(stage: ComputeWorkloadStage, fractionCompleted: Double, downloadedGB: Double? = nil, totalGB: Double? = nil, measuredVRAMGB: Double? = nil, oldServerStopped: Bool = false) {
        self.stage = stage
        self.fractionCompleted = fractionCompleted.isFinite ? min(1.0, max(0.0, fractionCompleted)) : 0.0
        self.downloadedGB = downloadedGB.flatMap { $0.isFinite ? max(0.0, $0) : nil }
        self.totalGB = totalGB.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil }
        self.measuredVRAMGB = measuredVRAMGB.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil }
        self.oldServerStopped = oldServerStopped
    }

    private enum CodingKeys: String, CodingKey { case stage, fractionCompleted, downloadedGB, totalGB, measuredVRAMGB, oldServerStopped }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(stage: try c.decode(ComputeWorkloadStage.self, forKey: .stage), fractionCompleted: try c.decode(Double.self, forKey: .fractionCompleted), downloadedGB: try c.decodeIfPresent(Double.self, forKey: .downloadedGB), totalGB: try c.decodeIfPresent(Double.self, forKey: .totalGB), measuredVRAMGB: try c.decodeIfPresent(Double.self, forKey: .measuredVRAMGB), oldServerStopped: try c.opt(.oldServerStopped, false))
    }
}

public struct ComputeTunnelHandle: Sendable, Equatable, Hashable, Codable {
    public let endpoint: String, localPort: Int, remotePort: Int, localURL: URL
    public let publicURL: URL?, publicExpiresAt: Date?, tunnelPID: Int32
    public init(endpoint: String, localPort: Int, remotePort: Int, localURL: URL, publicURL: URL? = nil, publicExpiresAt: Date? = nil, tunnelPID: Int32) {
        self.endpoint = endpoint; self.localPort = localPort; self.remotePort = remotePort; self.localURL = localURL
        self.publicURL = publicURL; self.publicExpiresAt = publicExpiresAt; self.tunnelPID = tunnelPID
    }
}

public struct ComputePublicExposureHandle: Sendable, Equatable, Hashable, Codable {
    public let publicURL: URL, expiresAt: Date?
    public var isSessionLifetime: Bool { expiresAt == nil }
    public init(publicURL: URL, expiresAt: Date? = nil) {
        self.publicURL = publicURL; self.expiresAt = expiresAt
    }
}

public enum ComputeSecretKind: String, Sendable, Equatable, Hashable, Codable, CaseIterable, Identifiable {
    case huggingFace, cloudflareTunnel, larkWebhookURL, larkWebhookSecret
    public var id: String { rawValue }
}

public struct ComputeSecretMetadata: Sendable, Equatable, Hashable, Codable {
    public let kind: ComputeSecretKind, isPresent: Bool, maskedPreview: String?, detectedWebhookProvider: ColabWebhookProvider?
    public init(
        kind: ComputeSecretKind,
        isPresent: Bool,
        maskedPreview: String?,
        detectedWebhookProvider: ColabWebhookProvider? = nil
    ) {
        self.kind = kind
        self.isPresent = isPresent
        self.maskedPreview = isPresent ? maskedPreview : nil
        self.detectedWebhookProvider = isPresent ? detectedWebhookProvider : nil
    }
    private enum CodingKeys: String, CodingKey { case kind, isPresent, maskedPreview, detectedWebhookProvider }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            kind: try c.decode(ComputeSecretKind.self, forKey: .kind),
            isPresent: try c.decode(Bool.self, forKey: .isPresent),
            maskedPreview: try c.decodeIfPresent(String.self, forKey: .maskedPreview),
            detectedWebhookProvider: try c.decodeIfPresent(ColabWebhookProvider.self, forKey: .detectedWebhookProvider)
        )
    }
}

public struct ComputeStopVerificationResult: Sendable, Equatable, Hashable, Codable {
    public let endpoint: String, verifiedStopped: Bool
    public init(endpoint: String, verifiedStopped: Bool) { self.endpoint = endpoint; self.verifiedStopped = verifiedStopped }
}

public struct ComputeKernelHeartbeatResult: Sendable, Equatable, Hashable, Codable {
    public let endpoint: String, timestamp: Date
    public init(endpoint: String, timestamp: Date = Date()) { self.endpoint = endpoint; self.timestamp = timestamp }
}

public struct ComputeArtifactSyncRequest: Sendable, Equatable, Hashable, Codable {
    public let accountID: String, sessionName: String?, endpoint: String, remoteDirectory: String, localDirectoryPath: String
    public let excludedDirectories: [String], maxFileBytes: Int64, minFileAgeSeconds: Double, timeoutSeconds: Int

    public init(accountID: String, sessionName: String?, endpoint: String, remoteDirectory: String, localDirectoryPath: String, excludedDirectories: [String], maxFileBytes: Int64 = 2_147_483_648, minFileAgeSeconds: Double = 2.0, timeoutSeconds: Int = 45) {
        self.accountID = accountID; self.sessionName = sessionName; self.endpoint = endpoint
        self.remoteDirectory = remoteDirectory; self.localDirectoryPath = localDirectoryPath; self.excludedDirectories = excludedDirectories
        self.maxFileBytes = max(1, maxFileBytes); self.minFileAgeSeconds = max(0.0, minFileAgeSeconds); self.timeoutSeconds = min(max(timeoutSeconds, 5), 180)
    }
}

public struct ComputeArtifactSyncResult: Sendable, Equatable, Hashable, Codable {
    public let remoteDirectory: String, localDirectoryPath: String
    public let scannedFiles: Int, downloadedFiles: Int, skippedUpToDateFiles: Int, skippedActiveFiles: Int, skippedOversizeFiles: Int
    public let downloadedBytes: Int64, remoteDirectoryMissing: Bool, completedAt: Date

    public init(remoteDirectory: String, localDirectoryPath: String, scannedFiles: Int, downloadedFiles: Int, skippedUpToDateFiles: Int, skippedActiveFiles: Int = 0, skippedOversizeFiles: Int = 0, downloadedBytes: Int64, remoteDirectoryMissing: Bool = false, completedAt: Date = Date()) {
        self.remoteDirectory = remoteDirectory; self.localDirectoryPath = localDirectoryPath
        self.scannedFiles = max(0, scannedFiles); self.downloadedFiles = max(0, downloadedFiles)
        self.skippedUpToDateFiles = max(0, skippedUpToDateFiles); self.skippedActiveFiles = max(0, skippedActiveFiles)
        self.skippedOversizeFiles = max(0, skippedOversizeFiles); self.downloadedBytes = max(0, downloadedBytes)
        self.remoteDirectoryMissing = remoteDirectoryMissing; self.completedAt = completedAt
    }
}

public struct ComputeHFModelMetadata: Sendable, Equatable, Hashable, Codable {
    public let repoID: String, isGated: Bool, weightsGBByQuant: [QuantizationPreset: Double]?, kvCacheGB: Double?
    public let hasGGUFFiles: Bool?, kvBytesPerToken: Double?, maxContextTokens: Int?
    public let autoWeightCandidatesGB: [Double]?, mmprojWeightGB: Double?

    public init(
        repoID: String,
        isGated: Bool,
        weightsGBByQuant: [QuantizationPreset: Double]?,
        kvCacheGB: Double?,
        hasGGUFFiles: Bool? = nil,
        kvBytesPerToken: Double? = nil,
        maxContextTokens: Int? = nil,
        autoWeightCandidatesGB: [Double]? = nil,
        mmprojWeightGB: Double? = nil
    ) {
        self.repoID = repoID; self.isGated = isGated; self.weightsGBByQuant = weightsGBByQuant; self.kvCacheGB = kvCacheGB
        self.hasGGUFFiles = hasGGUFFiles
        self.kvBytesPerToken = kvBytesPerToken.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil }
        self.maxContextTokens = maxContextTokens.flatMap { $0 > 0 ? $0 : nil }
        if let rawCands = autoWeightCandidatesGB {
            let valid = rawCands.filter { $0.isFinite && $0 > 0 }
            self.autoWeightCandidatesGB = valid.isEmpty ? nil : valid
        } else {
            self.autoWeightCandidatesGB = nil
        }
        self.mmprojWeightGB = mmprojWeightGB.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil }
    }

    private enum CodingKeys: String, CodingKey {
        case repoID, isGated, weightsGBByQuant, kvCacheGB, hasGGUFFiles, kvBytesPerToken, maxContextTokens
        case autoWeightCandidatesGB, mmprojWeightGB
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            repoID: try c.decode(String.self, forKey: .repoID),
            isGated: try c.opt(.isGated, false),
            weightsGBByQuant: try c.decodeIfPresent([QuantizationPreset: Double].self, forKey: .weightsGBByQuant),
            kvCacheGB: try c.decodeIfPresent(Double.self, forKey: .kvCacheGB),
            hasGGUFFiles: try c.decodeIfPresent(Bool.self, forKey: .hasGGUFFiles),
            kvBytesPerToken: try c.decodeIfPresent(Double.self, forKey: .kvBytesPerToken),
            maxContextTokens: try c.decodeIfPresent(Int.self, forKey: .maxContextTokens),
            autoWeightCandidatesGB: try c.decodeIfPresent([Double].self, forKey: .autoWeightCandidatesGB),
            mmprojWeightGB: try c.decodeIfPresent(Double.self, forKey: .mmprojWeightGB)
        )
    }
}

public enum HFModelCatalogCategory: String, Sendable, Equatable, Hashable, CaseIterable, Identifiable, Codable {
    case myModels
    case trending
    case reasoning
    case coding
    case vision
    case trustedQuants
    case flux
    case sdxl

    public var id: String { rawValue }
    public var isLocalOnly: Bool { self == .myModels }

    public static func categories(for recipe: ComputeRecipe) -> [HFModelCatalogCategory] {
        switch recipe {
        case .llm:
            return [.myModels, .trending, .reasoning, .coding, .vision, .trustedQuants]
        case .comfyui:
            return [.myModels, .trending, .flux, .sdxl]
        case .notebook:
            return [.myModels]
        }
    }
}

public enum HFModelCatalogSort: String, Sendable, Equatable, Hashable, CaseIterable, Identifiable, Codable {
    case trending
    case downloads
    case likes
    case recent

    public var id: String { rawValue }

    public var hfAPIParamValue: String {
        switch self {
        case .trending: return "trendingScore"
        case .downloads: return "downloads"
        case .likes: return "likes"
        case .recent: return "lastModified"
        }
    }
}

public struct ComputeHFModelSearchItem: Equatable, Hashable, Sendable, Identifiable, Codable {
    public var id: String { repoID }
    public let repoID: String, downloads: Int, likes: Int, isGated: Bool
    public let pipelineTag: String?
    public let trendingScore: Double?
    public let architecture: String?
    public let contextLength: Int?
    public let tags: [String]
    public let lastModified: String?

    public var author: String? {
        let parts = repoID.split(separator: "/", maxSplits: 1)
        return parts.count == 2 ? String(parts[0]) : nil
    }

    public var modelName: String {
        ComputeCustomModelEntry.defaultDisplayName(for: repoID)
    }

    public var isVision: Bool {
        if let pt = pipelineTag?.lowercased(),
           pt == "image-text-to-text" || pt == "image-to-text" || pt == "visual-question-answering" || pt == "any-to-any" {
            return true
        }
        if tags.contains(where: {
            let lo = $0.lowercased()
            return lo == "image-text-to-text" || lo == "image-to-text" || lo == "vision" || lo == "multimodal"
        }) {
            return true
        }
        let lo = repoID.lowercased()
        return lo.contains("-vl-") || lo.hasSuffix("-vl") || lo.contains("_vl_") || lo.contains("vl-gguf")
            || lo.contains("vision") || lo.contains("llava") || lo.contains("pixtral")
            || lo.contains("internvl") || lo.contains("minicpm-v")
    }

    public var isReasoning: Bool {
        if CodingAgentEndpointDescriptor.detectsReasoningSupport(modelID: repoID, customModelRepoID: repoID) {
            return true
        }
        return tags.contains(where: {
            let lo = $0.lowercased()
            return lo == "reasoning" || lo == "thinking" || lo == "cot" || lo == "chain-of-thought"
        })
    }

    public init(
        repoID: String,
        downloads: Int = 0,
        likes: Int = 0,
        isGated: Bool = false,
        pipelineTag: String? = nil,
        trendingScore: Double? = nil,
        architecture: String? = nil,
        contextLength: Int? = nil,
        tags: [String] = [],
        lastModified: String? = nil
    ) {
        self.repoID = repoID.trimmingCharacters(in: .whitespacesAndNewlines)
        self.downloads = max(0, downloads)
        self.likes = max(0, likes)
        self.isGated = isGated
        self.pipelineTag = nonEmptyTrimmed(pipelineTag)
        self.trendingScore = trendingScore.flatMap { $0.isFinite ? $0 : nil }
        self.architecture = nonEmptyTrimmed(architecture)
        self.contextLength = contextLength.flatMap { $0 > 0 ? $0 : nil }
        var seen = Set<String>()
        self.tags = tags.compactMap { raw in
            guard let t = nonEmptyTrimmed(raw), seen.insert(t.lowercased()).inserted else { return nil }
            return t
        }
        self.lastModified = nonEmptyTrimmed(lastModified)
    }

    private enum CodingKeys: String, CodingKey {
        case repoID, downloads, likes, isGated
        case pipelineTag, trendingScore, architecture, contextLength, tags, lastModified
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            repoID: try c.decode(String.self, forKey: .repoID),
            downloads: try c.opt(.downloads, 0),
            likes: try c.opt(.likes, 0),
            isGated: try c.opt(.isGated, false),
            pipelineTag: try c.decodeIfPresent(String.self, forKey: .pipelineTag),
            trendingScore: try c.decodeIfPresent(Double.self, forKey: .trendingScore),
            architecture: try c.decodeIfPresent(String.self, forKey: .architecture),
            contextLength: try c.decodeIfPresent(Int.self, forKey: .contextLength),
            tags: try c.opt(.tags, []),
            lastModified: try c.decodeIfPresent(String.self, forKey: .lastModified)
        )
    }
}

public enum ComputeBackendError: Error, Sendable, Equatable, Hashable {
    case keyringUnavailable, activeAccountNotAdopted, legacyTokenFileConflict
    case oauthAuthorizationRequired, oauthTimedOut, oauthRejected
    case allocationRefused412, precondition412(activeAssignments: Int?), acceleratorRejected400
    case allocationCapacity503, gatewayTimeout502_504, sessionLost404
    case sshConcurrencyLimit429, assignRateLimit429(retryAfterSeconds: Int?)
    case quotaExceeded403, denylisted403, localPortInUse(Int)
    case proxyGuardBlockedAssign, socks5MissingPySocks, proxyOffline, driveMountUnverified
    case stopUnverified(endpoint: String), tunnelStartupTimedOut(seconds: Int, detail: String?)
    case sshTunnelFailed(exitCode: Int32, detail: String?), cloudflareTunnelFailed(detail: String?), cloudflareRateLimited429(detail: String?)
    case toolchainMissing, cancelled, backendFailure(code: String)
}

// MARK: - Diagnostic Timeline & Copy-Ready Diagnostic Bundle Formatter

public struct ComputeDiagnosticTimelineEntry: Sendable, Equatable, Hashable, Codable {
    public let timestamp: Date, stage: String, durationSeconds: Double?, detail: String?

    public init(timestamp: Date, stage: String, durationSeconds: Double? = nil, detail: String? = nil) {
        self.timestamp = timestamp
        self.stage = stage.trimmingCharacters(in: .whitespacesAndNewlines)
        self.durationSeconds = durationSeconds.flatMap { ($0.isFinite && $0 >= 0) ? $0 : nil }
        self.detail = nonEmptyTrimmed(detail)
    }
}

public struct ComputeDiagnosticBundleInput: Sendable, Equatable, Hashable {
    public let generatedAt: Date, appVersion: String, proxyMode: String, proxyPort: Int?, pipelineStage: String
    public let endpoint: String?, gpuSummary: String?, modelSummary: String?, vramSummary: String?
    public let localSSHStatus: String, cloudflareStatus: String, timeline: [ComputeDiagnosticTimelineEntry]
    public let errorSummary: String?, errorDetailTail: String?, recentComputeLogs: [String], recentProxyLogs: [String]

    public init(generatedAt: Date = Date(), appVersion: String, proxyMode: String, proxyPort: Int? = nil, pipelineStage: String, endpoint: String? = nil, gpuSummary: String? = nil, modelSummary: String? = nil, vramSummary: String? = nil, localSSHStatus: String, cloudflareStatus: String, timeline: [ComputeDiagnosticTimelineEntry] = [], errorSummary: String? = nil, errorDetailTail: String? = nil, recentComputeLogs: [String] = [], recentProxyLogs: [String] = []) {
        self.generatedAt = generatedAt; self.appVersion = appVersion; self.proxyMode = proxyMode; self.proxyPort = proxyPort
        self.pipelineStage = pipelineStage; self.endpoint = endpoint; self.gpuSummary = gpuSummary; self.modelSummary = modelSummary
        self.vramSummary = vramSummary; self.localSSHStatus = localSSHStatus; self.cloudflareStatus = cloudflareStatus
        self.timeline = timeline; self.errorSummary = errorSummary; self.errorDetailTail = errorDetailTail
        self.recentComputeLogs = recentComputeLogs; self.recentProxyLogs = recentProxyLogs
    }
}

/// Pure, deterministic formatter producing sanitized, copy-ready Markdown diagnostic reports (CE #11 hardened & 100x+ faster).
public enum ComputeDiagnosticBundleFormatter: Sendable {
    public static let maxDetailCharacters: Int = 4_096
    public static let maxLogLinesPerSection: Int = 50
    private static let truncationPrefix: String = "... [truncated earlier output]\n"

    private struct CompiledRule: @unchecked Sendable {
        let regex: NSRegularExpression
        let template: String
        let requiredSubstring: String?
        let caseInsensitiveMatch: Bool
    }

    private static let redactionRules: [CompiledRule] = [
        (#"(?i)(--token(?:\s+|=)["']?)[^\s"']++"#, "$1[REDACTED]", "--token", true),
        (#"hf_[A-Za-z0-9]{8,}"#, "hf_[REDACTED]", "hf_", false),
        (#"ya29\.[A-Za-z0-9._-]{10,}"#, "ya29.[REDACTED]", "ya29.", false),
        (#"1//[A-Za-z0-9._-]{10,}"#, "1//[REDACTED]", "1//", false),
        (#"(?<![A-Za-z0-9._/-])4/[0-9A-Za-z._-]{10,}"#, "4/[REDACTED]", "4/", false),
        (#"AIza[0-9A-Za-z_-]{20,}"#, "AIza[REDACTED]", "AIza", false),
        (#"\bsk-[A-Za-z0-9_-]{16,}"#, "sk-[REDACTED]", "sk-", false),
        (#"(?i)(Bearer\s+|Basic\s+)[A-Za-z0-9._~+/=-]{8,}"#, "$1[REDACTED]", nil, false),
        (#"eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{5,}"#, "[REDACTED_TOKEN]", "eyJ", false),
        (#"eyJ[A-Za-z0-9+/=_-]{20,}"#, "[REDACTED_TOKEN]", "eyJ", false),
        (#"(?i)(["']?(?:set-)?cookie["']?\s*[:=]\s*["']?)[^\r\n"']++"#, "$1[REDACTED]", "cookie", true),
        (#"(?i)(["']?authorization["']?\s*[:=]\s*["']?(?:Bearer\s+|Basic\s+)?)[^\s"',;\}]++"#, "$1[REDACTED]", "authorization", true),
        (#"(?i)(["']?(?:CF_TUNNEL_TOKEN|TUNNEL_TOKEN|HF_TOKEN|HUGGING_FACE_HUB_TOKEN|access_token|refresh_token|id_token|client_secret|api_key|apikey|x-api-key|x-himalaya-key|x-colab-runtime-proxy-token|x-goog-colab-token|colab-runtime-proxy-token|password|passwd)["']?\s*[:=]\s*["']?)[^\s"',;\}]++"#, "$1[REDACTED]", nil, false),
        (#"(?i)([?&](?:token|access_token|refresh_token|api_key|key|code|secret|password|auth|state|login_hint|colab-runtime-proxy-token|x-amz-signature|x-amz-security-token|x-amz-credential|signature|sig)=)[^&\s#"']++"#, "$1[REDACTED]", "=", false),
        (#"([a-zA-Z][a-zA-Z0-9+.-]{0,15}://)([^/\s:@]++:[^/\s@]++)@"#, "$1[REDACTED]@", "://", false),
        (#"(?i)\b[a-z0-9][a-z0-9-]*+\.trycloudflare\.com\b"#, "<redacted>.trycloudflare.com", "trycloudflare.com", true),
        ("(?<![A-Za-z0-9._-])/" + "Users" + "/[A-Za-z0-9._-]++", "~", "/" + "Users" + "/", false)
    ].compactMap { p, t, sub, ci in
        (try? NSRegularExpression(pattern: p)).map { CompiledRule(regex: $0, template: t, requiredSubstring: sub, caseInsensitiveMatch: ci) }
    }

    private static let ipv4Rule: CompiledRule? = (try? NSRegularExpression(
        pattern: #"(?<![0-9.])(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})(?![0-9.])"#
    )).map { CompiledRule(regex: $0, template: "", requiredSubstring: ".", caseInsensitiveMatch: false) }

    public static func sanitizeAndTruncate(_ raw: String?, maxCharacters: Int = maxDetailCharacters, additionalSecrets: [String] = []) -> String? {
        guard let raw else { return nil }
        let limit = max(1, maxCharacters)
        let redacted = redactSecrets(stripANSIEscapes(raw), additionalSecrets: additionalSecrets)
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !redacted.isEmpty else { return nil }
        if redacted.count <= limit { return redacted }
        if limit <= truncationPrefix.count { return String(redacted.suffix(limit)) }
        return truncationPrefix + String(redacted.suffix(limit - truncationPrefix.count))
    }

    public static func format(_ input: ComputeDiagnosticBundleInput, additionalSecrets: [String] = []) -> String {
        let dash: (String?) -> String = { nonEmptyOrDash($0, additionalSecrets: additionalSecrets) }
        var lines: [String] = [
            "# Himalaya Compute Diagnostic Report", "",
            "## Environment & Runtime",
            "- Generated (UTC): \(formatISO8601UTC(input.generatedAt))",
            "- App Version: \(dash(input.appVersion))",
            input.proxyPort.flatMap { $0 > 0 ? "- Proxy Routing: \(dash(input.proxyMode)) (port \($0))" : nil } ?? "- Proxy Routing: \(dash(input.proxyMode))",
            "- Pipeline Stage: \(dash(input.pipelineStage))",
            "- Active Endpoint: \(dash(input.endpoint))",
            "- GPU: \(dash(input.gpuSummary))",
            "- Model: \(dash(input.modelSummary))",
            "- VRAM: \(dash(input.vramSummary))",
            "", "## Dual-Channel Status",
            "- Local SSH Tunnel: \(dash(input.localSSHStatus))",
            "- Cloudflare Tunnel: \(dash(input.cloudflareStatus))",
            "", "## Error & Stderr Tail",
            "- Summary: \(sanitizeAndTruncate(input.errorSummary, maxCharacters: 512, additionalSecrets: additionalSecrets) ?? "None")"
        ]
        if let tail = sanitizeAndTruncate(input.errorDetailTail, maxCharacters: maxDetailCharacters, additionalSecrets: additionalSecrets) {
            lines.append(contentsOf: ["```text", tail, "```"])
        } else { lines.append("- Detail Tail: None") }

        lines.append(contentsOf: ["", "## Stage Timeline"])
        if input.timeline.isEmpty {
            lines.append("- (no timeline entries)")
        } else {
            for e in input.timeline {
                var row = "- [\(formatISO8601UTC(e.timestamp))] \(dash(e.stage))"
                if let dur = e.durationSeconds { row += String(format: " (%.2fs)", dur) }
                if let detail = sanitizeAndTruncate(e.detail, maxCharacters: 256, additionalSecrets: additionalSecrets) { row += " — \(detail)" }
                lines.append(row)
            }
        }
        lines.append(contentsOf: ["", "## Recent Compute Logs"])
        appendSanitizedLogSection(input.recentComputeLogs, additionalSecrets: additionalSecrets, into: &lines)
        lines.append(contentsOf: ["", "## Recent Proxy Logs"])
        appendSanitizedLogSection(input.recentProxyLogs, additionalSecrets: additionalSecrets, into: &lines)
        return lines.joined(separator: "\n")
    }

    public static func redactSecrets(_ input: String, additionalSecrets: [String] = []) -> String {
        guard !input.isEmpty else { return input }
        var output = input
        if !additionalSecrets.isEmpty {
            for secret in Set(additionalSecrets.compactMap(nonEmptyTrimmed)).sorted(by: { $0.count > $1.count }) where output.contains(secret) {
                output = output.replacingOccurrences(of: secret, with: "[REDACTED]")
            }
        }
        for rule in redactionRules {
            if let req = rule.requiredSubstring {
                if rule.caseInsensitiveMatch {
                    if output.range(of: req, options: .caseInsensitive) == nil { continue }
                } else if !output.contains(req) { continue }
            }
            output = rule.regex.stringByReplacingMatches(in: output, options: [], range: NSRange(output.startIndex..<output.endIndex, in: output), withTemplate: rule.template)
        }
        return output.contains(".") ? redactExternalIPv4Addresses(output) : output
    }

    private static func appendSanitizedLogSection(_ logs: [String], additionalSecrets: [String], into lines: inout [String]) {
        let tail = logs.suffix(maxLogLinesPerSection).compactMap { sanitizeAndTruncate($0, maxCharacters: 512, additionalSecrets: additionalSecrets) }
        if tail.isEmpty { lines.append("- (no log lines)"); return }
        lines.append("```text"); lines.append(contentsOf: tail); lines.append("```")
    }

    private static func nonEmptyOrDash(_ value: String?, additionalSecrets: [String]) -> String {
        guard let trimmed = nonEmptyTrimmed(value) else { return "—" }
        return redactSecrets(stripANSIEscapes(trimmed), additionalSecrets: additionalSecrets)
    }

    private static func formatISO8601UTC(_ date: Date) -> String {
        let totalMs = Int64((date.timeIntervalSince1970 * 1000.0).rounded())
        var sec = time_t(totalMs >= 0 ? totalMs / 1000 : (totalMs - 999) / 1000)
        let ms = Int(totalMs - Int64(sec) * 1000)
        var t = tm()
        gmtime_r(&sec, &t)
        return String(format: "%04d-%02d-%02dT%02d:%02d:%02d.%03dZ", Int(t.tm_year) + 1900, Int(t.tm_mon) + 1, Int(t.tm_mday), Int(t.tm_hour), Int(t.tm_min), Int(t.tm_sec), ms)
    }

    private static func stripANSIEscapes(_ input: String) -> String {
        guard input.contains("\u{001B}") else { return input }
        var result = ""; result.reserveCapacity(input.count)
        let scalars = Array(input.unicodeScalars)
        var i = 0
        while i < scalars.count {
            if scalars[i].value == 0x1B, i + 1 < scalars.count {
                if scalars[i + 1] == "[" {
                    i += 2
                    while i < scalars.count { let v = scalars[i].value; i += 1; if v >= 0x40 && v <= 0x7E { break } }
                    continue
                } else if scalars[i + 1] == "]" {
                    i += 2
                    while i < scalars.count {
                        let v = scalars[i].value
                        if v == 0x07 { i += 1; break }
                        if v == 0x1B, i + 1 < scalars.count, scalars[i + 1] == "\\" { i += 2; break }
                        i += 1
                    }
                    continue
                }
            }
            result.unicodeScalars.append(scalars[i]); i += 1
        }
        return result
    }

    private static func redactExternalIPv4Addresses(_ input: String) -> String {
        guard let regex = ipv4Rule?.regex else { return input }
        let matches = regex.matches(in: input, options: [], range: NSRange(input.startIndex..<input.endIndex, in: input))
        guard !matches.isEmpty else { return input }
        var output = input
        for m in matches.reversed() {
            guard m.numberOfRanges == 5, let full = Range(m.range(at: 0), in: output),
                  let r1 = Range(m.range(at: 1), in: output), let a = Int(output[r1]), (0...255).contains(a),
                  let r2 = Range(m.range(at: 2), in: output), let b = Int(output[r2]), (0...255).contains(b),
                  let r3 = Range(m.range(at: 3), in: output), let c = Int(output[r3]), (0...255).contains(c),
                  let r4 = Range(m.range(at: 4), in: output), let d = Int(output[r4]), (0...255).contains(d)
            else { continue }
            if a == 127 || (a == 0 && b == 0 && c == 0 && d == 0) { continue }
            output.replaceSubrange(full, with: "[REDACTED_IP]")
        }
        return output
    }
}

public enum SystemActivityAssertionMode: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case none, preventAppNap, preventAppNapAndIdleSleep

    public var severityRank: Int {
        switch self {
        case .none: 0
        case .preventAppNap: 1
        case .preventAppNapAndIdleSleep: 2
        }
    }
}

public protocol SystemActivityAsserting: Sendable {
    @MainActor func updateActivity(mode: SystemActivityAssertionMode, reason: String)
}

/// Authoritative result of double-checking whether a remote Colab endpoint still exists via `list_assignments`.
public enum ComputeEndpointPresenceResult: Sendable, Equatable, Hashable {
    /// The endpoint is still present on the Colab control plane.
    case present
    /// Two consecutive clean `list_assignments` calls (with zero network/OAuth/keyring errors) confirmed the endpoint is absent.
    case confirmedGone
    /// Absence could not be proven authoritatively (network/proxy/OAuth/keyring/worker error). Never trigger `.sessionLost`.
    case inconclusive(reason: String)
}

/// Snapshot of the currently serving (or candidate) remote inference process recorded in `/tmp/himalaya/workload.json`.
public struct RemoteWorkloadServingInfo: Sendable, Equatable, Hashable, Codable {
    public let recipe: String?
    public let repo: String?
    public let quant: String?
    public let alias: String?
    public let pid: Int32?
    public let pgid: Int32?
    public let starttime: String?
    public let port: Int?
    public let measuredVRAMGB: Double?
    public let contextWindow: Int?

    public init(
        recipe: String? = nil,
        repo: String? = nil,
        quant: String? = nil,
        alias: String? = nil,
        pid: Int32? = nil,
        pgid: Int32? = nil,
        starttime: String? = nil,
        port: Int? = nil,
        measuredVRAMGB: Double? = nil,
        contextWindow: Int? = nil
    ) {
        self.recipe = recipe
        self.repo = repo
        self.quant = quant
        self.alias = alias
        self.pid = pid
        self.pgid = pgid
        self.starttime = starttime
        self.port = port
        self.measuredVRAMGB = measuredVRAMGB
        self.contextWindow = contextWindow
    }
}

/// Authoritative remote workload/swap truth parsed from `/tmp/himalaya/workload.json` + live process/health probe.
public struct RemoteWorkloadSnapshot: Sendable, Equatable, Hashable, Codable {
    public let epoch: Int
    public let phase: String
    public let stage: String?
    public let progress: Double
    public let downloadedGB: Double?
    public let totalGB: Double?
    public let oldServerStopped: Bool
    public let measuredVRAMGB: Double?
    public let serving: RemoteWorkloadServingInfo?
    public let candidate: RemoteWorkloadServingInfo?
    public let error: String?
    public let rolledBack: Bool
    public let isProcessAlive: Bool?
    public let isHealthy: Bool?
    public let updatedAtEpoch: Double?
    public let modelID: String?
    public let displayName: String?
    public let quantPref: String?
    public let measuredTokPerSec: Double?
    public let actualContextWindow: Int?
    public let mmprojFile: String?
    public let vmBootAtEpoch: TimeInterval?
    public let billingStartedAtEpoch: TimeInterval?

    public init(
        epoch: Int,
        phase: String,
        stage: String? = nil,
        progress: Double = 0.0,
        downloadedGB: Double? = nil,
        totalGB: Double? = nil,
        oldServerStopped: Bool = false,
        measuredVRAMGB: Double? = nil,
        serving: RemoteWorkloadServingInfo? = nil,
        candidate: RemoteWorkloadServingInfo? = nil,
        error: String? = nil,
        rolledBack: Bool = false,
        isProcessAlive: Bool? = nil,
        isHealthy: Bool? = nil,
        updatedAtEpoch: Double? = nil,
        modelID: String? = nil,
        displayName: String? = nil,
        quantPref: String? = nil,
        measuredTokPerSec: Double? = nil,
        actualContextWindow: Int? = nil,
        mmprojFile: String? = nil,
        vmBootAtEpoch: TimeInterval? = nil,
        billingStartedAtEpoch: TimeInterval? = nil
    ) {
        self.epoch = epoch
        self.phase = phase
        self.stage = stage
        self.progress = progress.isFinite ? min(1.0, max(0.0, progress)) : 0.0
        self.downloadedGB = downloadedGB
        self.totalGB = totalGB
        self.oldServerStopped = oldServerStopped
        self.measuredVRAMGB = measuredVRAMGB
        self.serving = serving
        self.candidate = candidate
        self.error = error
        self.rolledBack = rolledBack
        self.isProcessAlive = isProcessAlive
        self.isHealthy = isHealthy
        self.updatedAtEpoch = updatedAtEpoch
        self.modelID = nonEmptyTrimmed(modelID)
        self.displayName = nonEmptyTrimmed(displayName)
        self.quantPref = nonEmptyTrimmed(quantPref)
        self.measuredTokPerSec = measuredTokPerSec.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        self.actualContextWindow = actualContextWindow.flatMap { $0 > 0 ? $0 : nil }
        self.mmprojFile = nonEmptyTrimmed(mmprojFile)
        self.vmBootAtEpoch = vmBootAtEpoch.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        self.billingStartedAtEpoch = billingStartedAtEpoch.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
    }

    public static func parse(fromJSONObject obj: [String: Any]) -> RemoteWorkloadSnapshot? {
        guard let phase = (obj["phase"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !phase.isEmpty else {
            return nil
        }
        let servingDict = obj["serving"] as? [String: Any]
        func strField(_ keys: [String], fallbackServing: Bool = false) -> String? {
            for k in keys {
                if let s = nonEmptyTrimmed(obj[k] as? String) { return s }
            }
            if fallbackServing, let servingDict {
                for k in keys {
                    if let s = nonEmptyTrimmed(servingDict[k] as? String) { return s }
                }
            }
            return nil
        }
        func dblField(_ keys: [String], fallbackServing: Bool = false) -> Double? {
            for k in keys {
                if let v = (obj[k] as? NSNumber)?.doubleValue, v.isFinite { return v }
            }
            if fallbackServing, let servingDict {
                for k in keys {
                    if let v = (servingDict[k] as? NSNumber)?.doubleValue, v.isFinite { return v }
                }
            }
            return nil
        }
        func intField(_ keys: [String], fallbackServing: Bool = false) -> Int? {
            for k in keys {
                if let v = (obj[k] as? NSNumber)?.intValue { return v }
            }
            if fallbackServing, let servingDict {
                for k in keys {
                    if let v = (servingDict[k] as? NSNumber)?.intValue { return v }
                }
            }
            return nil
        }
        func parseServing(_ raw: Any?) -> RemoteWorkloadServingInfo? {
            guard let d = raw as? [String: Any] else { return nil }
            return RemoteWorkloadServingInfo(
                recipe: d["recipe"] as? String,
                repo: d["repo"] as? String,
                quant: d["quant"] as? String,
                alias: d["alias"] as? String,
                pid: (d["pid"] as? NSNumber)?.int32Value,
                pgid: (d["pgid"] as? NSNumber)?.int32Value,
                starttime: (d["starttime"] as? String) ?? (d["starttime"] as? NSNumber)?.stringValue,
                port: (d["port"] as? NSNumber)?.intValue,
                measuredVRAMGB: (d["measured_vram_gb"] as? NSNumber)?.doubleValue,
                contextWindow: (d["context_window"] as? NSNumber)?.intValue
            )
        }
        return RemoteWorkloadSnapshot(
            epoch: (obj["epoch"] as? NSNumber)?.intValue ?? 0,
            phase: phase,
            stage: obj["stage"] as? String,
            progress: (obj["progress"] as? NSNumber)?.doubleValue ?? 0.0,
            downloadedGB: (obj["downloaded_gb"] as? NSNumber)?.doubleValue,
            totalGB: (obj["total_gb"] as? NSNumber)?.doubleValue,
            oldServerStopped: (obj["old_server_stopped"] as? Bool) ?? false,
            measuredVRAMGB: (obj["measured_vram_gb"] as? NSNumber)?.doubleValue,
            serving: parseServing(obj["serving"]),
            candidate: parseServing(obj["candidate"]),
            error: (obj["error"] as? String).flatMap { $0.isEmpty ? nil : $0 },
            rolledBack: (obj["rolled_back"] as? Bool) ?? false,
            isProcessAlive: obj["is_process_alive"] as? Bool,
            isHealthy: obj["is_healthy"] as? Bool,
            updatedAtEpoch: (obj["updated_at"] as? NSNumber)?.doubleValue,
            modelID: strField(["model_id", "modelID"], fallbackServing: true),
            displayName: strField(["display_name", "displayName"], fallbackServing: true),
            quantPref: strField(["quant_pref", "quantPref"], fallbackServing: true),
            measuredTokPerSec: dblField(["measured_tok_per_sec", "measuredTokPerSec"], fallbackServing: true),
            actualContextWindow: intField(["actual_context_window", "actualContextWindow"], fallbackServing: true),
            mmprojFile: strField(["mmproj_file", "mmprojFile"], fallbackServing: true),
            vmBootAtEpoch: dblField(["vm_boot_at_epoch", "vmBootAtEpoch"]),
            billingStartedAtEpoch: dblField(["billing_started_at_epoch", "billingStartedAtEpoch"])
        )
    }

    /// Maps this remote truth snapshot to a deterministic `ColabModelSwapMachine.ReconcileOutcome` for VM reconciliation.
    public func toModelSwapReconcileOutcome(
        target: ComputeModelSwapTarget,
        previousConfig: ComputeDraftConfig
    ) -> ColabModelSwapMachine.ReconcileOutcome {
        let aliveAndHealthy = (isProcessAlive ?? (serving?.pid != nil)) && (isHealthy ?? (phase == "ready" || rolledBack))
        let targetConfig = target.applying(to: previousConfig)
        let targetAlias = CodingAgentEndpointDescriptor.makeModelAlias(for: targetConfig)
        let prevAlias = CodingAgentEndpointDescriptor.makeModelAlias(for: previousConfig)

        if rolledBack && (aliveAndHealthy || (isProcessAlive ?? true)) {
            return .previousModelLive(rolledBack: true)
        }

        if aliveAndHealthy, let serving {
            if phase == "cancelled" || phase == "failed" {
                return .previousModelLive(rolledBack: false)
            }
            if targetAlias != prevAlias {
                if let alias = serving.alias, alias == targetAlias {
                    return .targetLive(target)
                }
                if let alias = serving.alias, alias == prevAlias {
                    return .previousModelLive(rolledBack: false)
                }
            } else if targetConfig.recipe == .llm {
                let quantChanged = targetConfig.quantization != previousConfig.quantization
                let servingQuantRaw = serving.quant?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                var quantMatchesTarget: Bool? = nil
                var quantMatchesPrev: Bool? = nil
                if quantChanged, !servingQuantRaw.isEmpty {
                    if targetConfig.quantization.isConcrete {
                        quantMatchesTarget = (servingQuantRaw.caseInsensitiveCompare(targetConfig.quantization.rawValue) == .orderedSame)
                    }
                    if previousConfig.quantization.isConcrete {
                        quantMatchesPrev = (servingQuantRaw.caseInsensitiveCompare(previousConfig.quantization.rawValue) == .orderedSame)
                    }
                }

                let ctxChanged = targetConfig.effectiveContextLengthPreset != previousConfig.effectiveContextLengthPreset
                    || targetConfig.contextLength != previousConfig.contextLength
                var ctxMatchesTarget: Bool? = nil
                var ctxMatchesPrev: Bool? = nil
                if ctxChanged, let servingCtx = actualContextWindow ?? serving.contextWindow, servingCtx > 0 {
                    let resolvedVRAM = measuredVRAMGB ?? serving.measuredVRAMGB
                    let modelMax = (targetConfig.customModelRepoID == nil ? ComputeModelCatalog.model(id: targetConfig.modelID)?.maxContextTokens : nil)
                    let targetExpectedCtx = targetConfig.resolvedTargetContextWindow(measuredVRAMGB: resolvedVRAM, modelMaxContextTokens: modelMax)
                    let prevExpectedCtx = previousConfig.resolvedTargetContextWindow(measuredVRAMGB: resolvedVRAM, modelMaxContextTokens: modelMax)
                    if targetExpectedCtx != prevExpectedCtx {
                        ctxMatchesTarget = (servingCtx == targetExpectedCtx)
                        ctxMatchesPrev = (servingCtx == prevExpectedCtx)
                    }
                }

                if ctxMatchesPrev == true && ctxMatchesTarget != true {
                    return .previousModelLive(rolledBack: false)
                }
                if quantMatchesPrev == true && quantMatchesTarget != true {
                    return .previousModelLive(rolledBack: false)
                }
                if (quantChanged || ctxChanged),
                   (quantMatchesTarget ?? !quantChanged),
                   (ctxMatchesTarget ?? !ctxChanged),
                   (quantMatchesTarget == true || ctxMatchesTarget == true)
                {
                    return .targetLive(target)
                }
            }

            let targetRepoKey = (targetConfig.customModelRepoID ?? ComputeModelCatalog.model(id: targetConfig.modelID)?.hfRepoID)
                .flatMap { CanonicalHFRepoID.cacheKey($0) }
            let prevRepoKey = (previousConfig.customModelRepoID ?? ComputeModelCatalog.model(id: previousConfig.modelID)?.hfRepoID)
                .flatMap { CanonicalHFRepoID.cacheKey($0) }
            if let servingRepoKey = serving.repo.flatMap({ CanonicalHFRepoID.cacheKey($0) }), targetRepoKey != prevRepoKey {
                if servingRepoKey == targetRepoKey {
                    return .targetLive(target)
                }
                if servingRepoKey == prevRepoKey {
                    return .previousModelLive(rolledBack: false)
                }
            }

            let aliasUnambiguousForReady = serving.alias == nil || (serving.alias == targetAlias && targetAlias == prevAlias)
            if phase == "ready" && aliasUnambiguousForReady {
                return .targetLive(target)
            }
            if phase == "ready" && targetAlias == prevAlias {
                // Passive recovery where `target` and `previousConfig` share the same alias:
                // the remote server is alive, healthy, and ready; resolve the live serving target
                // instead of misreporting `.noServerRunning(.backendError)` when `oldServerStopped == true`.
                return .targetLive(resolvedLiveTarget(from: serving, fallback: target, previousConfig: previousConfig))
            }
            if !oldServerStopped {
                return .previousModelLive(rolledBack: false)
            }
        }
        let errLower = (error ?? "").lowercased()
        let reason: ColabModelSwapMachine.FailureReason
        if errLower.contains("oom") || errLower.contains("exited_early") || errLower.contains("stuck_old_server") {
            reason = .serverStartOrOOMFailed
        } else if errLower.contains("warmup_timeout") || errLower.contains("healthcheck_timeout") {
            reason = .healthCheckTimeout
        } else if errLower.contains("download") || errLower.contains("hf_") || errLower.contains("disk_insufficient") {
            reason = .downloadFailed
        } else if phase == "cancelled" && oldServerStopped {
            reason = .canceledAfterOldStopped
        } else {
            reason = .backendError
        }
        return .noServerRunning(reason: reason)
    }

    private func resolvedLiveTarget(
        from serving: RemoteWorkloadServingInfo,
        fallback: ComputeModelSwapTarget,
        previousConfig: ComputeDraftConfig
    ) -> ComputeModelSwapTarget {
        let recipe = serving.recipe.flatMap(ComputeRecipe.init(rawValue:)) ?? fallback.recipe
        let resolvedQuant: QuantizationPreset = {
            for candidate in [quantPref, serving.quant] {
                if let raw = nonEmptyTrimmed(candidate),
                   let preset = QuantizationPreset.allCases.first(where: { $0.rawValue.caseInsensitiveCompare(raw) == .orderedSame }) {
                    return preset
                }
            }
            return fallback.quantization
        }()
        let resolvedContext: ComputeContextLengthOption = {
            guard recipe == .llm else { return fallback.contextLength }
            guard let ctx = actualContextWindow ?? serving.contextWindow, ctx > 0,
                  let matched = ComputeContextLengthOption.matching(tokenCount: ctx)
            else { return fallback.contextLength }
            if fallback.contextLength == .auto {
                let resolvedVRAM = measuredVRAMGB ?? serving.measuredVRAMGB
                let autoCtx = CodingAgentEndpointDescriptor.recommendedContextWindow(
                    measuredVRAMGB: resolvedVRAM,
                    accelerator: previousConfig.accelerator
                )
                if ctx == autoCtx { return .auto }
            }
            return matched
        }()
        let servingRepoKey = serving.repo.flatMap { CanonicalHFRepoID.cacheKey($0) }
        if let modelID, let spec = ComputeModelCatalog.model(id: modelID), spec.recipe == recipe {
            let specRepoKey = spec.hfRepoID.flatMap { CanonicalHFRepoID.cacheKey($0) }
            if servingRepoKey == nil || specRepoKey == servingRepoKey {
                return ComputeModelSwapTarget(
                    recipe: recipe,
                    modelID: spec.id,
                    customModelRepoID: nil,
                    quantization: resolvedQuant,
                    contextLength: resolvedContext,
                    displayName: displayName ?? spec.displayName
                )
            }
        }
        if let servingRepoKey,
           let matched = ComputeModelCatalog.models(for: recipe).first(where: {
               $0.hfRepoID.flatMap { CanonicalHFRepoID.cacheKey($0) } == servingRepoKey
           }) {
            return ComputeModelSwapTarget(
                recipe: recipe,
                modelID: matched.id,
                customModelRepoID: nil,
                quantization: resolvedQuant,
                contextLength: resolvedContext,
                displayName: displayName ?? matched.displayName
            )
        }
        if let repo = nonEmptyTrimmed(serving.repo) {
            return ComputeModelSwapTarget(
                recipe: recipe,
                modelID: modelID ?? fallback.modelID,
                customModelRepoID: repo,
                quantization: resolvedQuant,
                contextLength: resolvedContext,
                displayName: displayName ?? ""
            )
        }
        if let alias = nonEmptyTrimmed(serving.alias),
           let matched = ComputeModelCatalog.models(for: recipe).first(where: {
               CodingAgentEndpointDescriptor.makeModelAlias(modelID: $0.id, customModelRepoID: nil) == alias
           }) {
            return ComputeModelSwapTarget(
                recipe: recipe,
                modelID: matched.id,
                customModelRepoID: nil,
                quantization: resolvedQuant,
                contextLength: resolvedContext,
                displayName: displayName ?? matched.displayName
            )
        }
        return ComputeModelSwapTarget(
            recipe: fallback.recipe,
            modelID: fallback.modelID,
            customModelRepoID: fallback.customModelRepoID,
            quantization: fallback.quantization,
            contextLength: resolvedContext,
            displayName: fallback.displayName
        )
    }
}

public protocol ComputeBackendService: Sendable {
    var isAppTerminating: Bool { get }
    func markAppTerminating()

    func listAccounts() async throws -> [ComputeAccountSummary]
    func adoptActiveKeyringAccount() async throws -> ComputeAccountSummary?
    func beginAccountAuthorization(reauthorizingAccountID: String?) async throws -> ComputeOAuthBeginResult
    func completeAccountAuthorization(authorizationCode: String, reauthorizingAccountID: String?) async throws -> ComputeAccountSummary
    func cancelAccountAuthorization() async
    func switchActiveAccount(accountID: String) async throws
    func removeAccount(accountID: String) async throws
    func removeAccount(accountID: String, activeLease: ActiveRunLease?) async throws
    func setActiveLeaseChecker(_ checker: (@Sendable (String) async -> Bool)?) async

    func fetchUsage(accountID: String) async throws -> ComputeUsageSnapshot
    func listServerSessions(accountID: String) async throws -> [ColabServerSession]
    func syncAccountUsageAndSessions(accountID: String) async throws -> (usage: ComputeUsageSnapshot, sessions: [ColabServerSession])

    func allocateSession(request: ComputeAllocationRequest) async throws -> ComputeAllocationResult
    func adoptExternalSession(accountID: String, endpoint: String) async throws -> String
    func releaseAdoptedExternalBinding(accountID: String, endpoint: String) async
    /// Closes only the local SSH forward while retaining the session entry in `colab-state.json`
    /// so subsequent heartbeats or reattaches reuse the existing remote Jupyter kernel without leaking a new one.
    func retainLocalSessionBinding(accountID: String, sessionName: String, endpoint: String) async
    func unlockEndpointForReattach(_ endpoint: String) async
    func stopAndVerifySession(accountID: String, endpoint: String, sessionName: String?, saveToDrive: Bool) async throws -> ComputeStopVerificationResult
    func stopAndVerifySession(accountID: String, endpoint: String, sessionName: String?, saveToDrive: Bool, releaseToken: UserReleaseToken) async throws -> ComputeStopVerificationResult
    func verifyEndpointAbsentTwice(accountID: String, endpoint: String) async -> ComputeEndpointPresenceResult
    func recoverManagedSession(for lease: ActiveRunLease) async throws -> ColabServerSession?
    func resetAssignWorkerPool() async

    func requestDriveMount(accountID: String, sessionName: String) async throws -> ComputeDriveMountChallenge
    func confirmDriveMountAndVerify(accountID: String, sessionName: String) async throws -> ComputeDriveMountResult
    func cancelPendingDriveMount(accountID: String, sessionName: String) async

    @discardableResult
    func bootstrapWorkload(accountID: String, sessionName: String, config: ComputeDraftConfig, maxRunMinutesOverride: Int?, preserveWatchdogDeadline: Bool, onProgress: @Sendable (ComputeWorkloadProgress) -> Void) async throws -> RemoteWorkloadSnapshot?
    func reconcileRemoteWorkload(accountID: String, endpoint: String, sessionName: String) async throws -> RemoteWorkloadSnapshot?
    func requestCancelRemoteSwap(accountID: String, endpoint: String, sessionName: String) async throws
    func extendWatchdogDeadline(accountID: String, sessionName: String, additionalSeconds: Int) async throws
    func sendKernelHeartbeat(accountID: String, sessionName: String, endpoint: String) async throws -> ComputeKernelHeartbeatResult
    func localDeviceIdentity() -> ColabDeviceIdentity
    func claimOrInspectRemoteShuttle(
        accountID: String,
        sessionName: String,
        mode: ColabShuttleClaimMode,
        device: ColabDeviceIdentity,
        expectedEpoch: Int?,
        handoffGraceSeconds: Int?
    ) async throws -> RemoteShuttleTruthSnapshot
    func sendKernelHeartbeatCheckingOwner(accountID: String, sessionName: String) async throws -> RemoteOwnerLease?
    func syncRemoteArtifacts(request: ComputeArtifactSyncRequest) async throws -> ComputeArtifactSyncResult

    func openLocalTunnel(accountID: String, sessionName: String?, endpoint: String, localPort: Int, remotePort: Int) async throws -> ComputeTunnelHandle
    func reapStaleRemoteSSHSessions(accountID: String, sessionName: String, endpoint: String, device: ColabDeviceIdentity, expectedEpoch: Int?) async throws -> RemoteSSHReapResult
    func closeLocalTunnel(endpoint: String) async
    func isLocalTunnelAlive(endpoint: String) async -> Bool
    func consumeTunnelInvalidationSignal(endpoint: String) async -> Bool
    func openCloudflareExposure(accountID: String, sessionName: String, remotePort: Int, exposureMinutes: Int) async throws -> ComputePublicExposureHandle
    func closeCloudflareExposure(accountID: String, sessionName: String) async
    func shutdownLocalSubprocessesOnly() async

    func loadSecretMetadata() async throws -> [ComputeSecretMetadata]
    func saveSecret(kind: ComputeSecretKind, value: String) async throws -> ComputeSecretMetadata
    func removeSecret(kind: ComputeSecretKind) async throws
    func ensureEd25519SSHKey(regenerate: Bool) async throws -> ComputeSSHKeyStatus

    func fetchHFModelMetadata(repoID: String) async throws -> ComputeHFModelMetadata
    func searchHFModels(query: String, limit: Int) async throws -> [ComputeHFModelSearchItem]
    func browseHFModels(
        recipe: ComputeRecipe,
        category: HFModelCatalogCategory,
        sort: HFModelCatalogSort,
        query: String,
        limit: Int
    ) async throws -> [ComputeHFModelSearchItem]
    func inspectToolchain(requiresPySocks: Bool) async throws -> ComputeToolchainReport
    func inspectToolchain(requiresPySocks: Bool, forceRefresh: Bool) async throws -> ComputeToolchainReport
    func runCheckItem(_ item: ComputeCheckItemID, accountID: String?, requiresPySocks: Bool) async -> ComputeCheckStatus

    func invalidateToolchainCache() async
    func currentCustomColabPath() async -> String?
    func updateCustomColabPath(_ path: String?) async
    /// Removes every stored Colab account (slots + active token). Throws if the backend cannot do it; never silently succeeds by default.
    func purgeAllAccountsAndKeychain() async throws
    /// Quiesces local subprocesses/caches before the toolchain is mutated.
    func prepareToolchainMutation() async
}

public struct ComputeToolchainOperationUnsupportedError: Error, Sendable, Equatable { public init() {} }

public extension ComputeBackendService {
    var isAppTerminating: Bool { false }
    func markAppTerminating() {}
    func removeAccount(accountID: String, activeLease: ActiveRunLease?) async throws {
        if let activeLease, activeLease.accountID == accountID, activeLease.isValid {
            throw ComputeBackendError.backendFailure(code: "active_run_lease_blocks_account_removal")
        }
        try await removeAccount(accountID: accountID)
    }
    func setActiveLeaseChecker(_ checker: (@Sendable (String) async -> Bool)?) async {}

    func syncAccountUsageAndSessions(accountID: String) async throws -> (usage: ComputeUsageSnapshot, sessions: [ColabServerSession]) {
        let usage = try await fetchUsage(accountID: accountID)
        let sessions = try await listServerSessions(accountID: accountID)
        return (usage: usage, sessions: sessions)
    }

    func stopAndVerifySession(accountID: String, endpoint: String, sessionName: String?, saveToDrive: Bool, releaseToken: UserReleaseToken) async throws -> ComputeStopVerificationResult {
        guard !isAppTerminating else {
            return ComputeStopVerificationResult(endpoint: endpoint, verifiedStopped: false)
        }
        guard releaseToken.authorizes(endpoint: endpoint) else {
            throw ComputeBackendError.backendFailure(code: "release_token_endpoint_mismatch")
        }
        return try await stopAndVerifySession(accountID: accountID, endpoint: endpoint, sessionName: sessionName, saveToDrive: saveToDrive)
    }

    func verifyEndpointAbsentTwice(accountID: String, endpoint: String) async -> ComputeEndpointPresenceResult {
        .inconclusive(reason: "unsupported")
    }
    func recoverManagedSession(for lease: ActiveRunLease) async throws -> ColabServerSession? { nil }
    func resetAssignWorkerPool() async {}
    func reconcileRemoteWorkload(accountID: String, endpoint: String, sessionName: String) async throws -> RemoteWorkloadSnapshot? { nil }
    func requestCancelRemoteSwap(accountID: String, endpoint: String, sessionName: String) async throws {}
    func consumeTunnelInvalidationSignal(endpoint: String) async -> Bool { false }
    func browseHFModels(
        recipe: ComputeRecipe,
        category: HFModelCatalogCategory,
        sort: HFModelCatalogSort,
        query: String,
        limit: Int
    ) async throws -> [ComputeHFModelSearchItem] {
        guard recipe != .notebook, !category.isLocalOnly else { return [] }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        return try await searchHFModels(query: trimmed, limit: limit)
    }

    func unlockEndpointForReattach(_ endpoint: String) async {}
    func retainLocalSessionBinding(accountID: String, sessionName: String, endpoint: String) async {
        await closeLocalTunnel(endpoint: endpoint)
    }
    func localDeviceIdentity() -> ColabDeviceIdentity {
        ColabDeviceIdentity(deviceID: "dev-unknown000000", deviceName: Host.current().localizedName ?? "Mac")
    }
    func claimOrInspectRemoteShuttle(
        accountID: String,
        sessionName: String,
        mode: ColabShuttleClaimMode,
        device: ColabDeviceIdentity,
        expectedEpoch: Int?,
        handoffGraceSeconds: Int?
    ) async throws -> RemoteShuttleTruthSnapshot {
        RemoteShuttleTruthSnapshot()
    }
    func sendKernelHeartbeatCheckingOwner(accountID: String, sessionName: String) async throws -> RemoteOwnerLease? {
        _ = try await sendKernelHeartbeat(accountID: accountID, sessionName: sessionName, endpoint: "")
        return nil
    }
    func inspectToolchain(requiresPySocks: Bool, forceRefresh: Bool) async throws -> ComputeToolchainReport { try await inspectToolchain(requiresPySocks: requiresPySocks) }
    func invalidateToolchainCache() async {}
    func currentCustomColabPath() async -> String? { nil }
    func updateCustomColabPath(_ path: String?) async {}
    func purgeAllAccountsAndKeychain() async throws { throw ComputeToolchainOperationUnsupportedError() }
    func prepareToolchainMutation() async {}

    @discardableResult
    func bootstrapWorkload(accountID: String, sessionName: String, config: ComputeDraftConfig, maxRunMinutesOverride: Int? = nil, onProgress: @Sendable (ComputeWorkloadProgress) -> Void) async throws -> RemoteWorkloadSnapshot? {
        try await bootstrapWorkload(accountID: accountID, sessionName: sessionName, config: config, maxRunMinutesOverride: maxRunMinutesOverride, preserveWatchdogDeadline: false, onProgress: onProgress)
    }
}

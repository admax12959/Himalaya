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

    /// Whether an active remote GPU running this recipe supports in-place model hot-swapping
    /// without releasing the Colab GPU or closing SSH/Cloudflare tunnels.
    public var supportsModelHotSwap: Bool {
        switch self {
        case .llm, .comfyui: return true
        case .notebook: return false
        }
    }
}

/// Supported Google Colab GPU accelerators.
///
/// Key contract:
/// - `l4`, `g4`, and `h100` do NOT support `--high-mem` (`supportsHighMem == false`), matching `colab_cli/client.py`.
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
    /// L4, G4, and H100 do not support `--high-mem` on the Colab backend and must NEVER emit it.
    public var supportsHighMem: Bool {
        switch self {
        case .t4, .a100:
            return true
        case .l4, .h100, .g4:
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

// MARK: - Sniper Cadence, Window Schedule, Candidates & Telemetry

/// Anti-ban base cadence for GPU allocation sniping (always combined with ±25% random jitter, >= 15s floor).
public enum SniperCadence: String, Sendable, Equatable, Hashable, Codable, CaseIterable, Identifiable {
    case balanced
    case steady
    case conservative

    public static let minimumJitteredSeconds: Int = 15
    public static let jitterRatio: Double = 0.25

    public var id: String { rawValue }

    public var baseSeconds: Int {
        switch self {
        case .balanced: return 30
        case .steady: return 60
        case .conservative: return 120
        }
    }

    /// Computes a deterministic jittered delay in seconds using `unitRandom` in `[0.0, 1.0]`.
    public func jitteredDelaySeconds(unitRandom: Double) -> Int {
        let clampedRandom = unitRandom.isFinite ? min(1.0, max(0.0, unitRandom)) : 0.5
        let factor = (1.0 - Self.jitterRatio) + (2.0 * Self.jitterRatio * clampedRandom)
        let scaled = Int((Double(baseSeconds) * factor).rounded())
        return max(Self.minimumJitteredSeconds, scaled)
    }
}

/// Recurrence mode for scheduled time-window GPU sniping.
public enum SniperRecurrence: String, Sendable, Equatable, Hashable, Codable, CaseIterable, Identifiable {
    case once
    case daily

    public var id: String { rawValue }
}

/// Minimal daily/one-shot `[start, end)` local time-window schedule (supports midnight wrap-around).
public struct SniperWindowSchedule: Sendable, Equatable, Hashable, Codable {
    public static let minimumWindowMinutes: Int = 15
    public static let minutesPerDay: Int = 1_440

    public let startMinute: Int
    public let endMinute: Int
    public let recurrence: SniperRecurrence

    public var crossesMidnight: Bool {
        endMinute < startMinute
    }

    public var durationMinutes: Int {
        if endMinute > startMinute {
            return endMinute - startMinute
        }
        return (Self.minutesPerDay - startMinute) + endMinute
    }

    public init?(startMinute: Int, endMinute: Int, recurrence: SniperRecurrence = .once) {
        guard (0..<Self.minutesPerDay).contains(startMinute),
              (0..<Self.minutesPerDay).contains(endMinute),
              startMinute != endMinute
        else {
            return nil
        }
        let duration = endMinute > startMinute
            ? (endMinute - startMinute)
            : ((Self.minutesPerDay - startMinute) + endMinute)
        guard duration >= Self.minimumWindowMinutes else {
            return nil
        }
        self.startMinute = startMinute
        self.endMinute = endMinute
        self.recurrence = recurrence
    }

    private enum CodingKeys: String, CodingKey {
        case startMinute
        case endMinute
        case recurrence
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let start = try container.decode(Int.self, forKey: .startMinute)
        let end = try container.decode(Int.self, forKey: .endMinute)
        let recurrence = try container.decodeIfPresent(SniperRecurrence.self, forKey: .recurrence) ?? .once
        guard let validated = SniperWindowSchedule(startMinute: start, endMinute: end, recurrence: recurrence) else {
            throw DecodingError.dataCorruptedError(
                forKey: .endMinute,
                in: container,
                debugDescription: "Invalid SniperWindowSchedule range or duration (<15m)"
            )
        }
        self = validated
    }
}

/// Concrete `[start, end)` wall-clock window interval.
public struct SniperWindowInterval: Sendable, Equatable, Hashable, Codable {
    public let start: Date
    public let end: Date

    public init(start: Date, end: Date) {
        self.start = start
        self.end = end
    }

    public func contains(_ date: Date) -> Bool {
        date >= start && date < end
    }
}

/// Pure DST-safe and midnight-wrap-safe calendar arithmetic for `SniperWindowSchedule`.
public enum SniperWindowMath {
    private static func date(
        onDayStart dayStart: Date,
        minuteOfDay: Int,
        repeatedTimePolicy: Calendar.RepeatedTimePolicy,
        calendar: Calendar
    ) -> Date? {
        let hour = minuteOfDay / 60
        let minute = minuteOfDay % 60
        return calendar.date(
            bySettingHour: hour,
            minute: minute,
            second: 0,
            of: dayStart,
            matchingPolicy: .nextTime,
            repeatedTimePolicy: repeatedTimePolicy,
            direction: .forward
        )
    }

    private static func intervalsAnchoredAt(
        startDay: Date,
        schedule: SniperWindowSchedule,
        calendar: Calendar
    ) -> [SniperWindowInterval] {
        let endDay: Date?
        if schedule.crossesMidnight {
            endDay = calendar.date(byAdding: .day, value: 1, to: startDay)
        } else {
            endDay = startDay
        }
        guard let resolvedEndDay = endDay else { return [] }

        var results: [SniperWindowInterval] = []
        for policy in [Calendar.RepeatedTimePolicy.first, .last] {
            guard let start = date(onDayStart: startDay, minuteOfDay: schedule.startMinute, repeatedTimePolicy: policy, calendar: calendar),
                  let end = date(onDayStart: resolvedEndDay, minuteOfDay: schedule.endMinute, repeatedTimePolicy: policy, calendar: calendar),
                  end > start
            else {
                continue
            }
            let interval = SniperWindowInterval(start: start, end: end)
            if !results.contains(interval) {
                results.append(interval)
            }
        }
        return results
    }

    private static func sortedCandidateIntervals(
        for schedule: SniperWindowSchedule,
        around anchorDate: Date,
        dayRange: ClosedRange<Int>,
        calendar: Calendar
    ) -> [SniperWindowInterval] {
        let anchorDay = calendar.startOfDay(for: anchorDate)
        var all: [SniperWindowInterval] = []
        for offset in dayRange {
            guard let anchor = calendar.date(byAdding: .day, value: offset, to: anchorDay) else { continue }
            for interval in intervalsAnchoredAt(startDay: anchor, schedule: schedule, calendar: calendar) {
                if !all.contains(interval) {
                    all.append(interval)
                }
            }
        }
        return all.sorted { lhs, rhs in
            if lhs.start != rhs.start { return lhs.start < rhs.start }
            return lhs.end < rhs.end
        }
    }

    /// Resolves whether `now` currently falls inside an active window and/or the next upcoming window.
    public static func resolveWindow(
        for schedule: SniperWindowSchedule,
        at now: Date,
        calendar: Calendar = .current
    ) -> (active: SniperWindowInterval?, next: SniperWindowInterval?) {
        let candidates = sortedCandidateIntervals(
            for: schedule,
            around: now,
            dayRange: -1...2,
            calendar: calendar
        )
        let active = candidates.first { $0.contains(now) }
        let nextAnchorTime = active?.end ?? now
        let next = candidates.first { $0.start >= nextAnchorTime && $0.start > now }
        return (active, next)
    }

    /// Returns the earliest upcoming window whose start is strictly after `date` (for `.daily` rollover).
    public static func nextWindow(
        for schedule: SniperWindowSchedule,
        after date: Date,
        calendar: Calendar = .current
    ) -> SniperWindowInterval? {
        let candidates = sortedCandidateIntervals(
            for: schedule,
            around: date,
            dayRange: -1...3,
            calendar: calendar
        )
        return candidates.first { $0.start > date }
    }
}

/// Concrete GPU allocation target inside a sniper fallback ladder.
public struct SniperCandidate: Sendable, Equatable, Hashable, Codable {
    public let accelerator: ColabAccelerator
    public let requestHighMem: Bool
    public let require80GB: Bool

    public init(
        accelerator: ColabAccelerator,
        requestHighMem: Bool = false,
        require80GB: Bool = false
    ) {
        self.accelerator = accelerator
        self.requestHighMem = accelerator.effectiveHighMemFlag(requested: requestHighMem)
        self.require80GB = accelerator.supports80GBStrictFilter && require80GB
    }

    /// Builds a VRAM-safe ordered fallback ladder from `config` without ever including GPUs too small for `model`.
    public static func buildCompatibleLadder(
        from config: ComputeDraftConfig,
        model: ComputeModelSpec?,
        allowFallbackTiers: Bool,
        allowRelaxHighMem: Bool
    ) -> [SniperCandidate] {
        let primary = SniperCandidate(
            accelerator: config.accelerator,
            requestHighMem: config.requestHighMem,
            require80GB: config.effectiveRequire80GB
        )
        var ladder: [SniperCandidate] = [primary]

        if allowRelaxHighMem && primary.requestHighMem {
            let relaxed = SniperCandidate(
                accelerator: primary.accelerator,
                requestHighMem: false,
                require80GB: primary.require80GB
            )
            if !ladder.contains(relaxed) {
                ladder.append(relaxed)
            }
        }

        guard allowFallbackTiers else {
            return ladder
        }

        // Ordered from highest compute tier down to lowest-cost fallback.
        let orderedTiers: [ColabAccelerator] = [.h100, .a100, .g4, .l4, .t4]
        let startRank = orderedTiers.firstIndex(of: config.accelerator) ?? 0
        let primaryCapacity = (config.accelerator == .a100 && !config.effectiveRequire80GB)
            ? config.accelerator.conservativeWorstCaseVRAMGB
            : config.accelerator.nominalVRAMGB

        let matchingModel: ComputeModelSpec? = {
            guard let model, model.recipe == config.recipe else { return nil }
            return model
        }()

        // If A100 strict 80GB is selected, allow fallback to unlocked A100 (40GB) only if model fits 40GB.
        if config.accelerator == .a100 && config.effectiveRequire80GB {
            let unlockedA100 = SniperCandidate(accelerator: .a100, requestHighMem: false, require80GB: false)
            if canFitCandidate(unlockedA100, baseConfig: config, model: matchingModel, minUnknownCapacityGB: primaryCapacity),
               !ladder.contains(unlockedA100)
            {
                ladder.append(unlockedA100)
            }
        }

        for tier in orderedTiers.dropFirst(startRank + 1) {
            let candidate = SniperCandidate(accelerator: tier, requestHighMem: false, require80GB: false)
            if canFitCandidate(candidate, baseConfig: config, model: matchingModel, minUnknownCapacityGB: primaryCapacity),
               !ladder.contains(candidate)
            {
                ladder.append(candidate)
            } else if tier.supports80GBStrictFilter {
                let strict80Candidate = SniperCandidate(accelerator: tier, requestHighMem: false, require80GB: true)
                if canFitCandidate(strict80Candidate, baseConfig: config, model: matchingModel, minUnknownCapacityGB: primaryCapacity),
                   !ladder.contains(strict80Candidate)
                {
                    ladder.append(strict80Candidate)
                }
            }
        }

        return ladder
    }

    private static func canFitCandidate(
        _ candidate: SniperCandidate,
        baseConfig: ComputeDraftConfig,
        model: ComputeModelSpec?,
        minUnknownCapacityGB: Double
    ) -> Bool {
        var probeConfig = baseConfig
        probeConfig.accelerator = candidate.accelerator
        probeConfig.requestHighMem = candidate.requestHighMem
        probeConfig.require80GB = candidate.require80GB
        let estimate = ComputeVRAMEstimator.estimate(config: probeConfig, model: model)
        switch estimate {
        case .estimated(let breakdown):
            return breakdown.fits
        case .unknown:
            return candidate.accelerator.conservativeWorstCaseVRAMGB >= minUnknownCapacityGB
        }
    }
}

/// Terminal non-retriable reason halting a sniper session cleanly.
public enum SniperHardBlockReason: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case oauthAuthorizationRequired
    case quotaExceeded403
    case denylisted403
    case rateLimit429CircuitBroken
    case precondition412Exhausted
    case acceleratorQuotaUnavailable
    case proxyUnavailable
    case balanceBelowFloor
    case launchGateBlocked
}

/// Persisted scheduled sniper preferences (`FIFOPersistenceQueue` + `AtomicFileStore` `0o600`).
public struct SniperScheduleConfig: Sendable, Equatable, Hashable, Codable {
    public static let minWindowAttempts: Int = 1
    public static let defaultWindowAttempts: Int = 180
    public static let maxWindowAttemptsLimit: Int = 360

    public var enabled: Bool
    public var schedule: SniperWindowSchedule
    public var cadence: SniperCadence
    public var allowFallbackTiers: Bool
    public var allowRelaxHighMem: Bool
    public var keepMacAwakeInWindow: Bool
    public var extendIdleGuardOnGrab: Bool
    public var maxWindowAttempts: Int {
        didSet { maxWindowAttempts = Self.clampWindowAttempts(maxWindowAttempts) }
    }

    public init(
        enabled: Bool = false,
        schedule: SniperWindowSchedule = SniperWindowSchedule(startMinute: 60, endMinute: 360, recurrence: .once)!,
        cadence: SniperCadence = .balanced,
        allowFallbackTiers: Bool = true,
        allowRelaxHighMem: Bool = true,
        keepMacAwakeInWindow: Bool = true,
        extendIdleGuardOnGrab: Bool = true,
        maxWindowAttempts: Int = SniperScheduleConfig.defaultWindowAttempts
    ) {
        self.enabled = enabled
        self.schedule = schedule
        self.cadence = cadence
        self.allowFallbackTiers = allowFallbackTiers
        self.allowRelaxHighMem = allowRelaxHighMem
        self.keepMacAwakeInWindow = keepMacAwakeInWindow
        self.extendIdleGuardOnGrab = extendIdleGuardOnGrab
        self.maxWindowAttempts = Self.clampWindowAttempts(maxWindowAttempts)
    }

    private enum CodingKeys: String, CodingKey {
        case enabled
        case schedule
        case cadence
        case allowFallbackTiers
        case allowRelaxHighMem
        case keepMacAwakeInWindow
        case extendIdleGuardOnGrab
        case maxWindowAttempts
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaultSchedule = SniperWindowSchedule(startMinute: 60, endMinute: 360, recurrence: .once)!
        let enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        let schedule = try container.decodeIfPresent(SniperWindowSchedule.self, forKey: .schedule) ?? defaultSchedule
        let cadence = try container.decodeIfPresent(SniperCadence.self, forKey: .cadence) ?? .balanced
        let allowFallback = try container.decodeIfPresent(Bool.self, forKey: .allowFallbackTiers) ?? true
        let allowRelax = try container.decodeIfPresent(Bool.self, forKey: .allowRelaxHighMem) ?? true
        let keepAwake = try container.decodeIfPresent(Bool.self, forKey: .keepMacAwakeInWindow) ?? true
        let extendGuard = try container.decodeIfPresent(Bool.self, forKey: .extendIdleGuardOnGrab) ?? true
        let maxAttempts = try container.decodeIfPresent(Int.self, forKey: .maxWindowAttempts) ?? Self.defaultWindowAttempts
        self.init(
            enabled: enabled,
            schedule: schedule,
            cadence: cadence,
            allowFallbackTiers: allowFallback,
            allowRelaxHighMem: allowRelax,
            keepMacAwakeInWindow: keepAwake,
            extendIdleGuardOnGrab: extendGuard,
            maxWindowAttempts: maxAttempts
        )
    }

    public static func clampWindowAttempts(_ value: Int) -> Int {
        min(maxWindowAttemptsLimit, max(minWindowAttempts, value))
    }
}

/// Outcome tag stored in local empirical win-rate telemetry.
public enum SniperTelemetryOutcome: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case acquired
    case capacityMiss
    case rateLimited429
    case precondition412
    case rejected400
    case hardBlocked
}

/// Single local allocation probe record (`hourOfDay` in `0...23`).
public struct SniperTelemetryRecord: Sendable, Equatable, Hashable, Codable {
    public let timestamp: Date
    public let hourOfDay: Int
    public let accelerator: ColabAccelerator
    public let outcome: SniperTelemetryOutcome

    public init(
        timestamp: Date,
        hourOfDay: Int,
        accelerator: ColabAccelerator,
        outcome: SniperTelemetryOutcome
    ) {
        self.timestamp = timestamp
        self.hourOfDay = min(23, max(0, hourOfDay))
        self.accelerator = accelerator
        self.outcome = outcome
    }
}

/// Empirical acquisition success rate summary for a local hour of day.
public struct SniperHourWinRateSummary: Sendable, Equatable, Hashable {
    public let hourOfDay: Int
    public let attempts: Int
    public let acquisitions: Int
    public let winRate: Double

    public init(hourOfDay: Int, attempts: Int, acquisitions: Int) {
        self.hourOfDay = hourOfDay
        self.attempts = max(0, attempts)
        self.acquisitions = max(0, acquisitions)
        self.winRate = self.attempts > 0 ? (Double(self.acquisitions) / Double(self.attempts)) : 0.0
    }
}

/// Bounded local ring buffer (`<= 500` records) summarizing empirical GPU sniping win rates by hour.
public struct SniperTelemetryRingBuffer: Sendable, Equatable, Hashable, Codable {
    public static let maxRecords: Int = 500

    public private(set) var records: [SniperTelemetryRecord]

    public init(records: [SniperTelemetryRecord] = []) {
        if records.count > Self.maxRecords {
            self.records = Array(records.suffix(Self.maxRecords))
        } else {
            self.records = records
        }
    }

    public mutating func record(_ entry: SniperTelemetryRecord) {
        records.append(entry)
        if records.count > Self.maxRecords {
            records.removeFirst(records.count - Self.maxRecords)
        }
    }

    /// Computes best observed local hours (sorted by win rate descending, then sample count descending).
    public func bestHours(
        for accelerator: ColabAccelerator? = nil,
        minSamples: Int = 3,
        limit: Int = 3
    ) -> [SniperHourWinRateSummary] {
        guard limit > 0 else { return [] }
        let threshold = max(1, minSamples)
        var countsByHour: [Int: (attempts: Int, wins: Int)] = [:]
        for item in records {
            if let accelerator, item.accelerator != accelerator {
                continue
            }
            var bucket = countsByHour[item.hourOfDay] ?? (0, 0)
            bucket.attempts += 1
            if item.outcome == .acquired {
                bucket.wins += 1
            }
            countsByHour[item.hourOfDay] = bucket
        }
        let summaries = countsByHour.compactMap { hour, stats -> SniperHourWinRateSummary? in
            guard stats.attempts >= threshold else { return nil }
            return SniperHourWinRateSummary(hourOfDay: hour, attempts: stats.attempts, acquisitions: stats.wins)
        }
        return summaries
            .sorted { lhs, rhs in
                if lhs.winRate != rhs.winRate {
                    return lhs.winRate > rhs.winRate
                }
                if lhs.attempts != rhs.attempts {
                    return lhs.attempts > rhs.attempts
                }
                return lhs.hourOfDay < rhs.hourOfDay
            }
            .prefix(limit)
            .map { $0 }
    }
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
    /// `0` means Cloudflare exposure follows the GPU session lifetime with no automatic countdown disconnect.
    public static let sessionLifetimeCloudflareMinutes: Int = 0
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
        defaultCloudflareMinutes: Int = ComputeGuardsConfig.sessionLifetimeCloudflareMinutes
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
        let cf = try container.decodeIfPresent(Int.self, forKey: .defaultCloudflareMinutes)
            ?? Self.sessionLifetimeCloudflareMinutes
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

    /// Clamps Cloudflare exposure minutes:
    /// - `<= 0` normalizes to `0` (`sessionLifetimeCloudflareMinutes`, i.e., follow GPU session without auto-disconnect).
    /// - Positive values clamp to `minCloudflareMinutes...maxCloudflareMinutes` (`5...1440`).
    public static func clampCloudflareMinutes(_ value: Int) -> Int {
        if value <= 0 {
            return sessionLifetimeCloudflareMinutes
        }
        return min(maxCloudflareMinutes, max(minCloudflareMinutes, value))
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
        enableCloudflareTunnel: Bool = true,
        cloudflareExposureMinutes: Int = ComputeGuardsConfig.sessionLifetimeCloudflareMinutes,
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
        let enableCloudflareTunnel = try container.decodeIfPresent(Bool.self, forKey: .enableCloudflareTunnel) ?? true
        let cloudflareExposureMinutes = try container.decodeIfPresent(Int.self, forKey: .cloudflareExposureMinutes)
            ?? ComputeGuardsConfig.sessionLifetimeCloudflareMinutes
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
        ComputeGuardsConfig.clampCloudflareMinutes(value)
    }

    private static func clampIdleMinutes(_ value: Int) -> Int {
        min(ComputeGuardsConfig.maxIdleMinutes, max(ComputeGuardsConfig.minIdleMinutes, value))
    }

    /// `true` when Cloudflare exposure follows the GPU session lifetime without an automatic countdown disconnect.
    public var isCloudflareSessionLifetime: Bool {
        cloudflareExposureMinutes == ComputeGuardsConfig.sessionLifetimeCloudflareMinutes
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
            enableCloudflareTunnel: true,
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

// MARK: - In-Place Model Hot-Swap Target & Planner

/// Declarative target model selection for in-place hot-swapping on a live Colab GPU.
/// Strictly scopes mutations to model identity and quantization; NEVER alters GPU, port, Drive, tunnel, or guard settings.
public struct ComputeModelSwapTarget: Sendable, Equatable, Hashable, Codable {
    public let recipe: ComputeRecipe
    public let modelID: String
    public let customModelRepoID: String?
    public let quantization: QuantizationPreset
    public let displayName: String

    public init(
        recipe: ComputeRecipe,
        modelID: String,
        customModelRepoID: String? = nil,
        quantization: QuantizationPreset = .auto,
        displayName: String = ""
    ) {
        let trimmedModelID = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedCustom = Self.normalizeCustomRepoID(customModelRepoID)
        let trimmedDisplay = displayName.trimmingCharacters(in: .whitespacesAndNewlines)

        self.recipe = recipe
        self.modelID = trimmedModelID
        self.customModelRepoID = normalizedCustom
        self.quantization = quantization
        if !trimmedDisplay.isEmpty {
            self.displayName = trimmedDisplay
        } else if let normalizedCustom {
            self.displayName = ComputeCustomModelEntry.defaultDisplayName(for: normalizedCustom)
        } else if let builtIn = ComputeModelCatalog.model(id: trimmedModelID) {
            self.displayName = builtIn.displayName
        } else {
            self.displayName = trimmedModelID
        }
    }

    private enum CodingKeys: String, CodingKey {
        case recipe
        case modelID
        case customModelRepoID
        case quantization
        case displayName
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let recipe = try container.decode(ComputeRecipe.self, forKey: .recipe)
        let modelID = try container.decodeIfPresent(String.self, forKey: .modelID) ?? recipe.defaultModelID
        let customModelRepoID = try container.decodeIfPresent(String.self, forKey: .customModelRepoID)
        let quantization = try container.decodeIfPresent(QuantizationPreset.self, forKey: .quantization) ?? .auto
        let displayName = try container.decodeIfPresent(String.self, forKey: .displayName) ?? ""
        self.init(
            recipe: recipe,
            modelID: modelID,
            customModelRepoID: customModelRepoID,
            quantization: quantization,
            displayName: displayName
        )
    }

    /// Builds a `ComputeModelSwapTarget` capturing the active model selection of `config` (e.g. for one-click restore).
    public static func fromConfig(_ config: ComputeDraftConfig, displayName: String? = nil) -> ComputeModelSwapTarget {
        ComputeModelSwapTarget(
            recipe: config.recipe,
            modelID: config.modelID,
            customModelRepoID: config.customModelRepoID,
            quantization: config.quantization,
            displayName: displayName ?? ""
        )
    }

    /// Returns a copy of `base` with ONLY model identity (`modelID` / `customModelRepoID`) and `quantization` replaced.
    /// GPU, `require80GB`, `requestHighMem`, `localPort`, Drive, Cloudflare, and cost-guard settings remain untouched.
    public func applying(to base: ComputeDraftConfig) -> ComputeDraftConfig {
        var updated = base
        if let customModelRepoID {
            updated.customModelRepoID = customModelRepoID
            if !modelID.isEmpty {
                updated.modelID = modelID
            }
        } else {
            updated.modelID = modelID
            updated.customModelRepoID = nil
        }
        updated.quantization = quantization
        return updated
    }

    /// Returns `true` when this target represents the exact same workload as `config` (preventing no-op hot-swaps).
    public func matches(_ config: ComputeDraftConfig) -> Bool {
        guard recipe == config.recipe else {
            return false
        }
        let configCustom = Self.normalizeCustomRepoID(config.customModelRepoID)
        if customModelRepoID != nil || configCustom != nil {
            guard customModelRepoID == configCustom else {
                return false
            }
        } else {
            guard modelID == config.modelID.trimmingCharacters(in: .whitespacesAndNewlines) else {
                return false
            }
        }
        if recipe == .llm {
            return quantization == config.quantization
        }
        return true
    }

    private static func normalizeCustomRepoID(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}

/// Fail-closed pre-swap admission verdict produced by `ComputeModelSwapPlanner.evaluate`.
public enum ComputeModelSwapVRAMVerdict: Sendable, Equatable, Hashable {
    /// Active session recipe does not support in-place model hot-swapping (e.g. `.notebook`).
    case unsupportedRecipe(ComputeRecipe)
    /// Target recipe differs from the currently running session recipe (cross-recipe hot-swap forbidden).
    case recipeMismatch(active: ComputeRecipe, target: ComputeRecipe)
    /// Target matches the currently serving model and quantization (no-op swap prevented).
    case sameAsCurrent
    /// Target model requires a Hugging Face token and none is configured.
    case missingHFToken(modelName: String)
    /// Target model exceeds the active GPU's measured (or conservative) VRAM capacity; hard-blocked to prevent OOM.
    case vramOverflow(ComputeVRAMEstimate)
    /// Target model VRAM footprint is unknown; requires explicit user confirmation before swapping.
    case requiresUnknownVRAMConfirmation(ComputeVRAMEstimate)
    /// Target model fits with tight VRAM headroom (`>= 88%` utilization); allowed with an inline caution warning.
    case allowedWithTightWarning(ComputeVRAMEstimate)
    /// Target model fits comfortably (or unknown VRAM was explicitly confirmed by the user).
    case allowed(ComputeVRAMEstimate)

    public var isAllowed: Bool {
        switch self {
        case .allowed, .allowedWithTightWarning:
            return true
        case .unsupportedRecipe, .recipeMismatch, .sameAsCurrent, .missingHFToken,
             .vramOverflow, .requiresUnknownVRAMConfirmation:
            return false
        }
    }

    public var isHardBlocked: Bool {
        switch self {
        case .unsupportedRecipe, .recipeMismatch, .sameAsCurrent, .missingHFToken, .vramOverflow:
            return true
        case .requiresUnknownVRAMConfirmation, .allowedWithTightWarning, .allowed:
            return false
        }
    }

    public var requiresConfirmation: Bool {
        if case .requiresUnknownVRAMConfirmation = self {
            return true
        }
        return false
    }

    public var isTightWarning: Bool {
        if case .allowedWithTightWarning = self {
            return true
        }
        return false
    }

    public var estimate: ComputeVRAMEstimate? {
        switch self {
        case .vramOverflow(let estimate),
             .requiresUnknownVRAMConfirmation(let estimate),
             .allowedWithTightWarning(let estimate),
             .allowed(let estimate):
            return estimate
        case .unsupportedRecipe, .recipeMismatch, .sameAsCurrent, .missingHFToken:
            return nil
        }
    }
}

/// Pure, deterministic fail-closed planner that validates an in-place model hot-swap against
/// the live GPU's actual measured VRAM before touching the remote server process.
public enum ComputeModelSwapPlanner: Sendable {
    /// VRAM utilization ratio (`requiredGB / capacityGB`) at or above which a fitting swap surfaces a tight-headroom warning.
    public static let tightUsageThresholdRatio: Double = 0.88

    public static func evaluate(
        target: ComputeModelSwapTarget,
        activeConfig: ComputeDraftConfig,
        activeMeasuredVRAMGB: Double?,
        hasHFToken: Bool,
        confirmedUnknownVRAM: Bool = false,
        targetModelSpec: ComputeModelSpec? = nil,
        activeAccelerator: ColabAccelerator? = nil
    ) -> ComputeModelSwapVRAMVerdict {
        guard activeConfig.recipe.supportsModelHotSwap else {
            return .unsupportedRecipe(activeConfig.recipe)
        }
        guard target.recipe == activeConfig.recipe else {
            return .recipeMismatch(active: activeConfig.recipe, target: target.recipe)
        }
        if target.matches(activeConfig) {
            return .sameAsCurrent
        }

        let resolvedSpec: ComputeModelSpec? = {
            if let explicit = targetModelSpec, explicit.recipe == target.recipe {
                return explicit
            }
            if target.customModelRepoID == nil,
               let builtIn = ComputeModelCatalog.model(id: target.modelID),
               builtIn.recipe == target.recipe
            {
                return builtIn
            }
            return nil
        }()

        if let spec = resolvedSpec, spec.requiresHFToken && !hasHFToken {
            return .missingHFToken(modelName: spec.displayName)
        }

        var candidateConfig = target.applying(to: activeConfig)
        if let activeAccelerator {
            candidateConfig.accelerator = activeAccelerator
            if !activeAccelerator.supports80GBStrictFilter {
                candidateConfig.require80GB = false
            }
        }
        let estimate = ComputeVRAMEstimator.estimate(
            config: candidateConfig,
            model: resolvedSpec,
            actualMeasuredVRAMGB: activeMeasuredVRAMGB
        )

        switch estimate {
        case .unknown:
            if confirmedUnknownVRAM {
                return .allowed(estimate)
            }
            return .requiresUnknownVRAMConfirmation(estimate)

        case .estimated(let breakdown):
            if !breakdown.fits {
                return .vramOverflow(estimate)
            }
            if breakdown.capacityGB > 0,
               breakdown.requiredGB >= breakdown.capacityGB * tightUsageThresholdRatio
            {
                return .allowedWithTightWarning(estimate)
            }
            return .allowed(estimate)
        }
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
    /// `true` ONLY when strict 80 GB filtering is requested on a mixed pool (`a100`); skips blocking post-alloc `nvidia-smi` otherwise.
    public let requiresBlockingVRAMProbe: Bool

    public init(
        accountID: String,
        sessionName: String,
        accelerator: ColabAccelerator,
        requestHighMem: Bool,
        require80GB: Bool,
        requiresBlockingVRAMProbe: Bool? = nil
    ) {
        self.accountID = accountID
        self.sessionName = sessionName
        self.accelerator = accelerator
        self.requestHighMem = accelerator.effectiveHighMemFlag(requested: requestHighMem)
        let effectiveStrict80 = accelerator.supports80GBStrictFilter && require80GB
        self.require80GB = effectiveStrict80
        self.requiresBlockingVRAMProbe = requiresBlockingVRAMProbe ?? effectiveStrict80
    }

    private enum CodingKeys: String, CodingKey {
        case accountID
        case sessionName
        case accelerator
        case requestHighMem
        case require80GB
        case requiresBlockingVRAMProbe
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let accountID = try container.decode(String.self, forKey: .accountID)
        let sessionName = try container.decode(String.self, forKey: .sessionName)
        let accelerator = try container.decode(ColabAccelerator.self, forKey: .accelerator)
        let requestHighMem = try container.decodeIfPresent(Bool.self, forKey: .requestHighMem) ?? false
        let require80GB = try container.decodeIfPresent(Bool.self, forKey: .require80GB) ?? false
        let blockingProbe = try container.decodeIfPresent(Bool.self, forKey: .requiresBlockingVRAMProbe)
        self.init(
            accountID: accountID,
            sessionName: sessionName,
            accelerator: accelerator,
            requestHighMem: requestHighMem,
            require80GB: require80GB,
            requiresBlockingVRAMProbe: blockingProbe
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

/// Throttled progress update emitted during remote workload bootstrap or in-place model hot-swap.
public struct ComputeWorkloadProgress: Sendable, Equatable, Hashable, Codable {
    public let stage: ComputeWorkloadStage
    public let fractionCompleted: Double
    public let downloadedGB: Double?
    public let totalGB: Double?
    public let measuredVRAMGB: Double?
    /// Indicates whether the previously running remote model server has already been stopped during an in-place swap.
    public let oldServerStopped: Bool

    public init(
        stage: ComputeWorkloadStage,
        fractionCompleted: Double,
        downloadedGB: Double? = nil,
        totalGB: Double? = nil,
        measuredVRAMGB: Double? = nil,
        oldServerStopped: Bool = false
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
        if let measured = measuredVRAMGB, measured.isFinite, measured > 0 {
            self.measuredVRAMGB = measured
        } else {
            self.measuredVRAMGB = nil
        }
        self.oldServerStopped = oldServerStopped
    }

    private enum CodingKeys: String, CodingKey {
        case stage
        case fractionCompleted
        case downloadedGB
        case totalGB
        case measuredVRAMGB
        case oldServerStopped
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let stage = try container.decode(ComputeWorkloadStage.self, forKey: .stage)
        let fractionCompleted = try container.decode(Double.self, forKey: .fractionCompleted)
        let downloadedGB = try container.decodeIfPresent(Double.self, forKey: .downloadedGB)
        let totalGB = try container.decodeIfPresent(Double.self, forKey: .totalGB)
        let measuredVRAMGB = try container.decodeIfPresent(Double.self, forKey: .measuredVRAMGB)
        let oldServerStopped = try container.decodeIfPresent(Bool.self, forKey: .oldServerStopped) ?? false
        self.init(
            stage: stage,
            fractionCompleted: fractionCompleted,
            downloadedGB: downloadedGB,
            totalGB: totalGB,
            measuredVRAMGB: measuredVRAMGB,
            oldServerStopped: oldServerStopped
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
/// When `expiresAt == nil`, exposure runs in session-lifetime mode (no automatic countdown disconnect).
public struct ComputePublicExposureHandle: Sendable, Equatable, Hashable, Codable {
    public let publicURL: URL
    public let expiresAt: Date?
    public let hasQuickAccessKey: Bool

    public var isSessionLifetime: Bool {
        expiresAt == nil
    }

    public init(publicURL: URL, expiresAt: Date? = nil, hasQuickAccessKey: Bool) {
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
    case precondition412(activeAssignments: Int?)
    case acceleratorRejected400
    case allocationCapacity503
    case gatewayTimeout502_504
    case sessionLost404
    case sshConcurrencyLimit429
    case assignRateLimit429(retryAfterSeconds: Int?)
    case quotaExceeded403
    case denylisted403
    case localPortInUse(Int)
    case proxyGuardBlockedAssign
    case socks5MissingPySocks
    case proxyOffline
    case driveMountUnverified
    case stopUnverified(endpoint: String)
    case tunnelStartupTimedOut(seconds: Int, detail: String?)
    case sshTunnelFailed(exitCode: Int32, detail: String?)
    case cloudflareTunnelFailed(detail: String?)
    case toolchainMissing
    case cancelled
    case backendFailure(code: String)
}

// MARK: - Diagnostic Timeline & Copy-Ready Diagnostic Bundle Formatter

/// Structured stage milestone entry recorded across a Colab Compute launch/session lifecycle.
public struct ComputeDiagnosticTimelineEntry: Sendable, Equatable, Hashable, Codable {
    public let timestamp: Date
    public let stage: String
    public let durationSeconds: Double?
    public let detail: String?

    public init(
        timestamp: Date,
        stage: String,
        durationSeconds: Double? = nil,
        detail: String? = nil
    ) {
        self.timestamp = timestamp
        self.stage = stage.trimmingCharacters(in: .whitespacesAndNewlines)
        if let duration = durationSeconds, duration.isFinite, duration >= 0 {
            self.durationSeconds = duration
        } else {
            self.durationSeconds = nil
        }
        if let trimmed = detail?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
            self.detail = trimmed
        } else {
            self.detail = nil
        }
    }
}

/// Complete, pure input snapshot for formatting a copy-ready Compute diagnostic report.
public struct ComputeDiagnosticBundleInput: Sendable, Equatable, Hashable {
    public let generatedAt: Date
    public let appVersion: String
    public let proxyMode: String
    public let proxyPort: Int?
    public let pipelineStage: String
    public let endpoint: String?
    public let gpuSummary: String?
    public let modelSummary: String?
    public let vramSummary: String?
    public let localSSHStatus: String
    public let cloudflareStatus: String
    public let timeline: [ComputeDiagnosticTimelineEntry]
    public let errorSummary: String?
    public let errorDetailTail: String?
    public let recentComputeLogs: [String]
    public let recentProxyLogs: [String]

    public init(
        generatedAt: Date = Date(),
        appVersion: String,
        proxyMode: String,
        proxyPort: Int? = nil,
        pipelineStage: String,
        endpoint: String? = nil,
        gpuSummary: String? = nil,
        modelSummary: String? = nil,
        vramSummary: String? = nil,
        localSSHStatus: String,
        cloudflareStatus: String,
        timeline: [ComputeDiagnosticTimelineEntry] = [],
        errorSummary: String? = nil,
        errorDetailTail: String? = nil,
        recentComputeLogs: [String] = [],
        recentProxyLogs: [String] = []
    ) {
        self.generatedAt = generatedAt
        self.appVersion = appVersion
        self.proxyMode = proxyMode
        self.proxyPort = proxyPort
        self.pipelineStage = pipelineStage
        self.endpoint = endpoint
        self.gpuSummary = gpuSummary
        self.modelSummary = modelSummary
        self.vramSummary = vramSummary
        self.localSSHStatus = localSSHStatus
        self.cloudflareStatus = cloudflareStatus
        self.timeline = timeline
        self.errorSummary = errorSummary
        self.errorDetailTail = errorDetailTail
        self.recentComputeLogs = recentComputeLogs
        self.recentProxyLogs = recentProxyLogs
    }
}

/// Pure, deterministic formatter that produces a sanitized, copy-ready Markdown diagnostic report
/// with secret redaction, ANSI stripping, and bounded stderr tails (`<= 4096` chars).
public enum ComputeDiagnosticBundleFormatter: Sendable {
    public static let maxDetailCharacters: Int = 4_096
    public static let maxLogLinesPerSection: Int = 50
    private static let truncationPrefix: String = "... [truncated earlier output]\n"

    /// Strips ANSI escape sequences, redacts common credentials/tokens, and keeps the trailing
    /// `maxCharacters` characters (tail-preserving so root-cause stderr lines stay intact).
    public static func sanitizeAndTruncate(
        _ raw: String?,
        maxCharacters: Int = maxDetailCharacters
    ) -> String? {
        guard let raw else { return nil }
        let limit = max(1, maxCharacters)
        let stripped = stripANSIEscapes(raw)
        let redacted = redactSecrets(stripped)
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !redacted.isEmpty else { return nil }
        if redacted.count <= limit {
            return redacted
        }
        if limit <= truncationPrefix.count {
            return String(redacted.suffix(limit))
        }
        let keepCount = limit - truncationPrefix.count
        return truncationPrefix + String(redacted.suffix(keepCount))
    }

    /// Formats a clean, self-contained Markdown diagnostic bundle suitable for clipboard copy & issue reports.
    public static func format(_ input: ComputeDiagnosticBundleInput) -> String {
        var lines: [String] = []
        lines.append("# Himalaya Compute Diagnostic Report")
        lines.append("")
        lines.append("## Environment & Runtime")
        lines.append("- Generated (UTC): \(formatISO8601UTC(input.generatedAt))")
        lines.append("- App Version: \(nonEmptyOrDash(input.appVersion))")
        if let port = input.proxyPort, port > 0 {
            lines.append("- Proxy Routing: \(nonEmptyOrDash(input.proxyMode)) (port \(port))")
        } else {
            lines.append("- Proxy Routing: \(nonEmptyOrDash(input.proxyMode))")
        }
        lines.append("- Pipeline Stage: \(nonEmptyOrDash(input.pipelineStage))")
        lines.append("- Active Endpoint: \(nonEmptyOrDash(input.endpoint))")
        lines.append("- GPU: \(nonEmptyOrDash(input.gpuSummary))")
        lines.append("- Model: \(nonEmptyOrDash(input.modelSummary))")
        lines.append("- VRAM: \(nonEmptyOrDash(input.vramSummary))")

        lines.append("")
        lines.append("## Dual-Channel Status")
        lines.append("- Local SSH Tunnel: \(nonEmptyOrDash(input.localSSHStatus))")
        lines.append("- Cloudflare Tunnel: \(nonEmptyOrDash(input.cloudflareStatus))")

        lines.append("")
        lines.append("## Error & Stderr Tail")
        if let summary = sanitizeAndTruncate(input.errorSummary, maxCharacters: 512) {
            lines.append("- Summary: \(summary)")
        } else {
            lines.append("- Summary: None")
        }
        if let detailTail = sanitizeAndTruncate(input.errorDetailTail, maxCharacters: maxDetailCharacters) {
            lines.append("```text")
            lines.append(detailTail)
            lines.append("```")
        } else {
            lines.append("- Detail Tail: None")
        }

        lines.append("")
        lines.append("## Stage Timeline")
        if input.timeline.isEmpty {
            lines.append("- (no timeline entries)")
        } else {
            for entry in input.timeline {
                let ts = formatISO8601UTC(entry.timestamp)
                let stage = nonEmptyOrDash(entry.stage)
                var row = "- [\(ts)] \(stage)"
                if let dur = entry.durationSeconds {
                    row += String(format: " (%.2fs)", dur)
                }
                if let detail = sanitizeAndTruncate(entry.detail, maxCharacters: 256) {
                    row += " — \(detail)"
                }
                lines.append(row)
            }
        }

        lines.append("")
        lines.append("## Recent Compute Logs")
        appendSanitizedLogSection(input.recentComputeLogs, into: &lines)

        lines.append("")
        lines.append("## Recent Proxy Logs")
        appendSanitizedLogSection(input.recentProxyLogs, into: &lines)

        return lines.joined(separator: "\n")
    }

    private static func appendSanitizedLogSection(_ logs: [String], into lines: inout [String]) {
        let tail = logs.suffix(maxLogLinesPerSection)
            .compactMap { sanitizeAndTruncate($0, maxCharacters: 512) }
        if tail.isEmpty {
            lines.append("- (no log lines)")
            return
        }
        lines.append("```text")
        lines.append(contentsOf: tail)
        lines.append("```")
    }

    private static func nonEmptyOrDash(_ value: String?) -> String {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return "—"
        }
        return redactSecrets(stripANSIEscapes(trimmed))
    }

    private static func formatISO8601UTC(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    private static func stripANSIEscapes(_ input: String) -> String {
        guard input.contains("\u{001B}") else { return input }
        var result = ""
        result.reserveCapacity(input.count)
        let scalars = Array(input.unicodeScalars)
        var i = 0
        while i < scalars.count {
            if scalars[i].value == 0x1B, i + 1 < scalars.count {
                let next = scalars[i + 1]
                if next == "[" {
                    // CSI sequence: ESC [ ... final byte 0x40...0x7E
                    i += 2
                    while i < scalars.count {
                        let v = scalars[i].value
                        i += 1
                        if v >= 0x40 && v <= 0x7E {
                            break
                        }
                    }
                    continue
                } else if next == "]" {
                    // OSC sequence: ESC ] ... terminated by BEL (0x07) or ST (ESC \)
                    i += 2
                    while i < scalars.count {
                        let v = scalars[i].value
                        if v == 0x07 {
                            i += 1
                            break
                        }
                        if v == 0x1B, i + 1 < scalars.count, scalars[i + 1] == "\\" {
                            i += 2
                            break
                        }
                        i += 1
                    }
                    continue
                }
            }
            result.unicodeScalars.append(scalars[i])
            i += 1
        }
        return result
    }

    private static func redactSecrets(_ input: String) -> String {
        var output = input
        let patterns: [(String, String)] = [
            // CLI --token <tok> or --token=<tok> (including quoted forms)
            (#"(?i)(--token(?:\s+|=)["']?)[^\s"']+"#, "$1[REDACTED]"),
            // Hugging Face, Google OAuth access/refresh/auth-code, Google API keys, generic sk- API keys
            (#"hf_[A-Za-z0-9]{8,}"#, "hf_[REDACTED]"),
            (#"ya29\.[A-Za-z0-9._-]{10,}"#, "ya29.[REDACTED]"),
            (#"1//[A-Za-z0-9._-]{10,}"#, "1//[REDACTED]"),
            (#"(?<![A-Za-z0-9._/-])4/[0-9A-Za-z._-]{10,}"#, "4/[REDACTED]"),
            (#"AIza[0-9A-Za-z_-]{20,}"#, "AIza[REDACTED]"),
            (#"\bsk-[A-Za-z0-9_-]{16,}"#, "sk-[REDACTED]"),
            // Bearer / Basic tokens (quoted or unquoted)
            (#"(?i)(Bearer\s+|Basic\s+)[A-Za-z0-9._~+/=-]{8,}"#, "$1[REDACTED]"),
            // 3-part JWTs AND single-segment Base64 JSON tokens (e.g., cloudflared eyJhIjoi...)
            (#"eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{5,}"#, "[REDACTED_TOKEN]"),
            (#"eyJ[A-Za-z0-9+/=_-]{20,}"#, "[REDACTED_TOKEN]"),
            // Cookie / Set-Cookie headers or JSON keys (may include spaces & semicolons up to quote/newline)
            (#"(?i)("?(?:set-)?cookie"?\s*[:=]\s*["']?)[^\r\n"']+"#, "$1[REDACTED]"),
            // Authorization header / JSON key (preserving optional Bearer/Basic scheme)
            (#"(?i)("?authorization"?\s*[:=]\s*["']?(?:Bearer\s+|Basic\s+)?)[^\s"',;\}]+"#, "$1[REDACTED]"),
            // Common env/header/JSON secret key-value pairs (quoted or unquoted)
            (#"(?i)("?(?:CF_TUNNEL_TOKEN|HF_TOKEN|HUGGING_FACE_HUB_TOKEN|access_token|refresh_token|id_token|client_secret|api_key|apikey|x-api-key|x-himalaya-key|password|passwd)"?\s*[:=]\s*["']?)[^\s"',;\}]+"#, "$1[REDACTED]"),
            // Sensitive URL query parameters
            (#"(?i)([?&](?:token|access_token|refresh_token|api_key|key|code|secret|password)=)[^&\s#"']+"#, "$1[REDACTED]"),
            // URL userinfo credentials
            (#"([a-zA-Z][a-zA-Z0-9+.-]*://)([^/\s:@]+:[^/\s@]+)@"#, "$1[REDACTED]@"),
            // macOS local home directory path redaction
            ("(?<![A-Za-z0-9._-])/" + "Users" + "/[A-Za-z0-9._-]+", "~")
        ]
        for (pattern, replacement) in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: []) {
                let range = NSRange(output.startIndex..<output.endIndex, in: output)
                output = regex.stringByReplacingMatches(in: output, options: [], range: range, withTemplate: replacement)
            }
        }
        return redactExternalIPv4Addresses(output)
    }

    private static func redactExternalIPv4Addresses(_ input: String) -> String {
        guard let regex = try? NSRegularExpression(
            pattern: #"(?<![0-9.])(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})(?![0-9.])"#,
            options: []
        ) else {
            return input
        }
        let fullRange = NSRange(input.startIndex..<input.endIndex, in: input)
        let matches = regex.matches(in: input, options: [], range: fullRange)
        guard !matches.isEmpty else { return input }

        var output = input
        for match in matches.reversed() {
            guard match.numberOfRanges == 5,
                  let full = Range(match.range(at: 0), in: output),
                  let r1 = Range(match.range(at: 1), in: output),
                  let r2 = Range(match.range(at: 2), in: output),
                  let r3 = Range(match.range(at: 3), in: output),
                  let r4 = Range(match.range(at: 4), in: output),
                  let a = Int(output[r1]), (0...255).contains(a),
                  let b = Int(output[r2]), (0...255).contains(b),
                  let c = Int(output[r3]), (0...255).contains(c),
                  let d = Int(output[r4]), (0...255).contains(d)
            else {
                continue
            }
            // Keep loopback (127.x.x.x) and wildcard bind (0.0.0.0) intact for local port diagnostics.
            if a == 127 || (a == 0 && b == 0 && c == 0 && d == 0) {
                continue
            }
            output.replaceSubrange(full, with: "[REDACTED_IP]")
        }
        return output
    }
}

/// App Nap / idle sleep assertion mode for active sniping windows (zero `launchctl` or host touch).
public enum SystemActivityAssertionMode: String, Sendable, Equatable, Hashable, Codable {
    case none
    case preventAppNap
    case preventAppNapAndIdleSleep
}

/// Protocol implemented in `HimalayaInfra` via `ProcessInfo.processInfo.beginActivity` and mocked in tests.
public protocol SystemActivityAsserting: Sendable {
    @MainActor func updateActivity(mode: SystemActivityAssertionMode, reason: String)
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
    func bootstrapWorkload(
        accountID: String,
        sessionName: String,
        config: ComputeDraftConfig,
        maxRunMinutesOverride: Int?,
        onProgress: @Sendable (ComputeWorkloadProgress) -> Void
    ) async throws
    func bootstrapWorkload(
        accountID: String,
        sessionName: String,
        config: ComputeDraftConfig,
        maxRunMinutesOverride: Int?,
        preserveWatchdogDeadline: Bool,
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

public extension ComputeBackendService {
    func bootstrapWorkload(
        accountID: String,
        sessionName: String,
        config: ComputeDraftConfig,
        maxRunMinutesOverride _: Int?,
        onProgress: @Sendable (ComputeWorkloadProgress) -> Void
    ) async throws {
        try await bootstrapWorkload(
            accountID: accountID,
            sessionName: sessionName,
            config: config,
            onProgress: onProgress
        )
    }

    func bootstrapWorkload(
        accountID: String,
        sessionName: String,
        config: ComputeDraftConfig,
        maxRunMinutesOverride: Int?,
        preserveWatchdogDeadline _: Bool,
        onProgress: @Sendable (ComputeWorkloadProgress) -> Void
    ) async throws {
        try await bootstrapWorkload(
            accountID: accountID,
            sessionName: sessionName,
            config: config,
            maxRunMinutesOverride: maxRunMinutesOverride,
            onProgress: onProgress
        )
    }
}

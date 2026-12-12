import Foundation

// MARK: - Internal Normalization Helpers

private func normalizedSlotToken(_ raw: String?) -> String? {
    guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
          !trimmed.isEmpty,
          !trimmed.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F })
    else { return nil }
    return trimmed
}

private func nonNegativeFiniteDouble(_ value: Double) -> Double {
    value.isFinite ? max(0.0, value) : 0.0
}

// MARK: - Multi-Slot Lifecycle & Value Types

/// Explicit operational phase of a single slot managed by `ComputeMultiSlotCoordinator`.
public enum ComputeSlotLifecyclePhase: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case idle
    case sniperActive
    case starting
    case running
    case parkedForShuttle
    case stopping

    public var isIdle: Bool { self == .idle }
    public var isBusy: Bool { self != .idle }

    /// Phases that are valid targets for `attachEndpoint(_:to:phase:)`.
    public var allowsEndpointAttachment: Bool {
        switch self {
        case .starting, .running, .parkedForShuttle: true
        case .idle, .sniperActive, .stopping: false
        }
    }

    /// Phases that structurally require a live attached remote endpoint.
    public var requiresEndpoint: Bool {
        self == .running || self == .parkedForShuttle
    }

    /// Phases that structurally forbid holding an attached remote endpoint.
    public var forbidsEndpoint: Bool {
        self == .idle || self == .sniperActive
    }
}

/// Pure value-type record describing a single compute slot tracked by `ComputeMultiSlotCoordinator`.
public struct ComputeSlotRecord: Sendable, Equatable, Hashable, Identifiable {
    public let id: ComputeSlotID
    public var recipe: ComputeRecipe
    public var accelerator: ColabAccelerator
    public var accountID: String?
    public var localPort: Int
    public var displayAlias: String
    public var phase: ComputeSlotLifecyclePhase
    public var endpoint: String?
    public var activityMode: SystemActivityAssertionMode

    public init(
        id: ComputeSlotID,
        recipe: ComputeRecipe,
        accelerator: ColabAccelerator? = nil,
        accountID: String? = nil,
        localPort: Int,
        displayAlias: String,
        phase: ComputeSlotLifecyclePhase = .idle,
        endpoint: String? = nil,
        activityMode: SystemActivityAssertionMode = .none
    ) {
        self.id = id
        self.recipe = recipe
        self.accelerator = accelerator ?? recipe.defaultAccelerator
        self.accountID = normalizedSlotToken(accountID)
        self.localPort = localPort
        self.displayAlias = displayAlias
        self.phase = phase
        self.endpoint = normalizedSlotToken(endpoint)
        self.activityMode = phase == .idle ? .none : activityMode
    }

    /// True whenever this slot holds a live Colab VM endpoint burning compute units on its bound account.
    public var isBillingRemoteVM: Bool {
        endpoint != nil
    }

    public var isIdle: Bool {
        phase == .idle && endpoint == nil
    }

    public var isBusy: Bool {
        !isIdle
    }
}

/// Structured validation errors when verifying an explicit local port for a slot.
public enum ComputeSlotPortValidationError: Sendable, Equatable, Hashable {
    case invalidPort(ComputePortValidationError)
    case outsideAllowedRange
    case conflictWithSlot(ComputeSlotID)
    case excludedPort(Int)
}

/// Fail-closed mutation errors returned by `ComputeMultiSlotCoordinator`.
public enum ComputeMultiSlotError: Error, Sendable, Equatable, Hashable {
    case duplicateSlotID(ComputeSlotID)
    case slotNotFound(ComputeSlotID)
    case slotNotIdle(ComputeSlotID, phase: ComputeSlotLifecyclePhase)
    case cannotCloseNonIdleSlot(ComputeSlotID, phase: ComputeSlotLifecyclePhase)
    case cannotCloseLastSlot(ComputeSlotID)
    case noAvailableLocalPort
    case portValidationFailed(ComputeSlotPortValidationError)
    case invalidEndpoint
    case invalidTargetPhaseForAttach(ComputeSlotLifecyclePhase)
    case slotStoppingCannotAttach(ComputeSlotID)
    case slotAlreadyOwnsDifferentEndpoint(slotID: ComputeSlotID, currentEndpoint: String, requestedEndpoint: String)
    case endpointAlreadyOwned(endpoint: String, ownerSlotID: ComputeSlotID)
    case slotRequiresEndpoint(ComputeSlotID)
    case invalidStateTransition(slotID: ComputeSlotID, from: ComputeSlotLifecyclePhase, to: ComputeSlotLifecyclePhase)
    case codingAgentRequiresLLMSlot(ComputeSlotID, actualRecipe: ComputeRecipe)
    case codingAgentRequiresRunningSlot(ComputeSlotID, actualPhase: ComputeSlotLifecyclePhase)
}

/// Outcome of claiming, transferring, or releasing single-owner global Coding Agent ownership.
public struct ComputeCodingAgentOwnershipChange: Sendable, Equatable, Hashable {
    public let previousOwnerSlotID: ComputeSlotID?
    public let newOwnerSlotID: ComputeSlotID?

    public init(previousOwnerSlotID: ComputeSlotID?, newOwnerSlotID: ComputeSlotID?) {
        self.previousOwnerSlotID = previousOwnerSlotID
        self.newOwnerSlotID = newOwnerSlotID
    }

    public var didChange: Bool {
        previousOwnerSlotID != newOwnerSlotID
    }

    /// True when global Coding Agent files should be written/switched to `newOwnerSlotID`.
    public var shouldRewriteGlobalCodingAgentConfig: Bool {
        newOwnerSlotID != nil && newOwnerSlotID != previousOwnerSlotID
    }

    /// True ONLY when ownership transitioned from an active owner to `nil`.
    public var shouldClearGlobalCodingAgentConfig: Bool {
        previousOwnerSlotID != nil && newOwnerSlotID == nil
    }
}

/// Scoped outcome returned when initiating or completing a stop/cancel on one slot.
public struct ComputeSlotStopOutcome: Sendable, Equatable, Hashable {
    public let slotID: ComputeSlotID
    public let previousPhase: ComputeSlotLifecyclePhase
    public let newPhase: ComputeSlotLifecyclePhase
    public let detachedEndpoint: String?
    public let previousCodingAgentOwnerWasThisSlot: Bool
    public let shouldClearGlobalCodingAgentConfig: Bool

    public init(
        slotID: ComputeSlotID,
        previousPhase: ComputeSlotLifecyclePhase,
        newPhase: ComputeSlotLifecyclePhase,
        detachedEndpoint: String?,
        previousCodingAgentOwnerWasThisSlot: Bool,
        shouldClearGlobalCodingAgentConfig: Bool
    ) {
        self.slotID = slotID
        self.previousPhase = previousPhase
        self.newPhase = newPhase
        self.detachedEndpoint = detachedEndpoint
        self.previousCodingAgentOwnerWasThisSlot = previousCodingAgentOwnerWasThisSlot
        self.shouldClearGlobalCodingAgentConfig = shouldClearGlobalCodingAgentConfig
    }
}

/// Per-account aggregated billing state across all active slots bound to `accountID`.
public struct ComputeAccountBillingAggregate: Sendable, Equatable, Hashable {
    public let accountID: String
    public let activeBillingSlotIDs: [ComputeSlotID]
    public let allowsSingleCardBurnRateCalibration: Bool
    public let totalEstimatedBurnRateCUPerHour: Double
    public let totalIncrementalCostCU: Double
    public let baselineBalanceCU: Double?
    public let estimatedRemainingBalanceCU: Double?
    public let balanceFloorCU: Double
    public let isBalanceFloorAlertTriggered: Bool
    public let estimatedRemainingHours: Double?

    public var activeBillingSlotCount: Int {
        activeBillingSlotIDs.count
    }

    public init(
        accountID: String,
        activeBillingSlotIDs: [ComputeSlotID],
        allowsSingleCardBurnRateCalibration: Bool,
        totalEstimatedBurnRateCUPerHour: Double,
        totalIncrementalCostCU: Double,
        baselineBalanceCU: Double?,
        estimatedRemainingBalanceCU: Double?,
        balanceFloorCU: Double,
        isBalanceFloorAlertTriggered: Bool,
        estimatedRemainingHours: Double?
    ) {
        self.accountID = accountID
        self.activeBillingSlotIDs = activeBillingSlotIDs
        self.allowsSingleCardBurnRateCalibration = allowsSingleCardBurnRateCalibration
        self.totalEstimatedBurnRateCUPerHour = nonNegativeFiniteDouble(totalEstimatedBurnRateCUPerHour)
        self.totalIncrementalCostCU = nonNegativeFiniteDouble(totalIncrementalCostCU)
        self.baselineBalanceCU = baselineBalanceCU.flatMap { $0.isFinite ? max(0.0, $0) : nil }
        self.estimatedRemainingBalanceCU = estimatedRemainingBalanceCU.flatMap { $0.isFinite ? max(0.0, $0) : nil }
        self.balanceFloorCU = nonNegativeFiniteDouble(balanceFloorCU)
        self.isBalanceFloorAlertTriggered = isBalanceFloorAlertTriggered
        self.estimatedRemainingHours = estimatedRemainingHours.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
    }
}

/// Summary produced when restoring persisted multi-slot leases and armed snipers into a coordinator.
public struct ComputeSlotRestoreReport: Sendable, Equatable, Hashable {
    public let restoredLeaseSlotIDs: [ComputeSlotID]
    public let restoredSniperSlotIDs: [ComputeSlotID]
    public let remappedPortsBySlotID: [ComputeSlotID: Int]
    public let skippedLeaseEndpoints: [String]

    public init(
        restoredLeaseSlotIDs: [ComputeSlotID],
        restoredSniperSlotIDs: [ComputeSlotID],
        remappedPortsBySlotID: [ComputeSlotID: Int],
        skippedLeaseEndpoints: [String]
    ) {
        self.restoredLeaseSlotIDs = restoredLeaseSlotIDs
        self.restoredSniperSlotIDs = restoredSniperSlotIDs
        self.remappedPortsBySlotID = remappedPortsBySlotID
        self.skippedLeaseEndpoints = skippedLeaseEndpoints
    }
}

// MARK: - ComputeMultiSlotCoordinator

/// Pure, deterministic, `Sendable` coordinator enforcing all 6 multi-slot invariants:
/// 1. 1-to-1 endpoint ownership disjointness and managed-endpoint exclusion for external orphan views.
/// 2. Local port mutual exclusion across all active/pending/armed slots with deterministic auto-increment skipping reserved ports (`8080`).
/// 3. Single-owner global Coding Agent binding (at most 1 running LLM slot; non-owner stop never clears global config).
/// 4. Per-account billing aggregation and fail-closed single-card burn-rate calibration gating.
/// 5. Max-level `SystemActivityAssertionMode` aggregation across slots.
/// 6. Scoped slot lifecycle, deduplicated aliases, fail-closed idle-only close, and strict stop/cancel sibling isolation.
public struct ComputeMultiSlotCoordinator: Sendable, Equatable, Hashable {
    /// Himalaya reserved compute ports that must never be allocated to any slot.
    public static let reservedPorts: Set<Int> = [ComputeDraftConfig.forbiddenColabRuntimePort]

    public static let defaultAllowedPortRange: ClosedRange<Int> =
        ComputeDraftConfig.minAllowedPort...ComputeDraftConfig.maxAllowedPort

    public let allowedPortRange: ClosedRange<Int>
    public private(set) var slots: [ComputeSlotRecord]
    public private(set) var codingAgentOwnerSlotID: ComputeSlotID?
    public private(set) var selectedSlotID: ComputeSlotID?

    public init(allowedPortRange: ClosedRange<Int> = ComputeMultiSlotCoordinator.defaultAllowedPortRange) {
        let lower = max(ComputeDraftConfig.minAllowedPort, min(ComputeDraftConfig.maxAllowedPort, allowedPortRange.lowerBound))
        let upper = max(ComputeDraftConfig.minAllowedPort, min(ComputeDraftConfig.maxAllowedPort, allowedPortRange.upperBound))
        self.allowedPortRange = lower <= upper ? (lower...upper) : Self.defaultAllowedPortRange
        self.slots = []
        self.codingAgentOwnerSlotID = nil
        self.selectedSlotID = nil
    }

    // MARK: - Queries

    public func slot(for id: ComputeSlotID) -> ComputeSlotRecord? {
        slots.first { $0.id == id }
    }

    public var managedEndpoints: Set<String> {
        Set(slots.compactMap(\.endpoint))
    }

    public var reservedAndUsedPorts: Set<Int> {
        Self.reservedPorts.union(slots.map(\.localPort))
    }

    public func ownerSlotID(forEndpoint endpoint: String) -> ComputeSlotID? {
        guard let normalized = normalizedSlotToken(endpoint) else { return nil }
        return slots.first(where: { $0.endpoint == normalized })?.id
    }

    public func canAttachEndpoint(_ endpoint: String, for slotID: ComputeSlotID) -> Bool {
        guard let normalized = normalizedSlotToken(endpoint),
              let slot = slot(for: slotID),
              slot.phase != .stopping
        else { return false }
        if let current = slot.endpoint, current != normalized {
            return false
        }
        if let owner = ownerSlotID(forEndpoint: normalized), owner != slotID {
            return false
        }
        return true
    }

    /// Excludes every endpoint currently managed by any slot (starting, running, parked, or stopping)
    /// so `OrphanInstancesBannerMachine` only surfaces genuinely unmanaged external Colab VMs.
    public func filterUnmanagedExternalEndpoints(_ endpoints: [String]) -> [String] {
        let managed = managedEndpoints
        var result: [String] = []
        var seen = Set<String>()
        for raw in endpoints {
            guard let normalized = normalizedSlotToken(raw),
                  !managed.contains(normalized),
                  seen.insert(normalized).inserted
            else { continue }
            result.append(normalized)
        }
        return result
    }

    /// Excludes every `ColabServerSession` whose endpoint is currently managed by any slot.
    public func filterUnmanagedExternalSessions(_ sessions: [ColabServerSession]) -> [ColabServerSession] {
        let managed = managedEndpoints
        return sessions.filter { session in
            guard let normalized = normalizedSlotToken(session.endpoint) else { return false }
            return !managed.contains(normalized)
        }
    }

    public func canCloseSlot(_ slotID: ComputeSlotID, preserveAtLeastOne: Bool = false) -> Bool {
        guard let slot = slot(for: slotID), slot.isIdle else { return false }
        if preserveAtLeastOne && slots.count <= 1 { return false }
        return true
    }

    // MARK: - Alias & Port Allocation

    public static func baseAlias(for recipe: ComputeRecipe) -> String {
        switch recipe {
        case .llm: "LLM"
        case .comfyui: "ComfyUI"
        case .notebook: "Notebook"
        }
    }

    /// Deterministically computes a unique human-readable alias (e.g. `LLM`, `LLM #2`, `Notebook`).
    public func nextDisplayAlias(for recipe: ComputeRecipe, ignoringSlotID: ComputeSlotID? = nil) -> String {
        let base = Self.baseAlias(for: recipe)
        let existing = Set(slots.filter { $0.id != ignoringSlotID }.map(\.displayAlias))
        if !existing.contains(base) {
            return base
        }
        var suffix = 2
        while existing.contains("\(base) #\(suffix)") {
            suffix += 1
        }
        return "\(base) #\(suffix)"
    }

    /// Validates an explicit local port choice against reserved ports (`8080`), TCP user range,
    /// caller-supplied exclusions, and every other slot's reserved/active port.
    public func validateLocalPort(
        _ port: Int,
        for slotID: ComputeSlotID?,
        excluding extraExcluded: Set<Int> = []
    ) -> ComputeSlotPortValidationError? {
        if let baseError = ComputeDraftConfig.validatePort(port) {
            return .invalidPort(baseError)
        }
        if !allowedPortRange.contains(port) {
            return .outsideAllowedRange
        }
        if Self.reservedPorts.contains(port) {
            return .invalidPort(.reservedByColab8080)
        }
        if extraExcluded.contains(port) {
            return .excludedPort(port)
        }
        if let conflicting = slots.first(where: { $0.id != slotID && $0.localPort == port }) {
            return .conflictWithSlot(conflicting.id)
        }
        return nil
    }

    /// Deterministically allocates a free valid local port starting at `preferred` and incrementing upward
    /// (wrapping around `allowedPortRange.lowerBound`), skipping reserved Himalaya ports (`8080`),
    /// `excluding`, and all ports already held by other slots. Fails closed (`nil`) if exhausted.
    public func allocateLocalPort(
        preferred: Int,
        excluding extraExcluded: Set<Int> = [],
        ignoringSlotID: ComputeSlotID? = nil
    ) -> Int? {
        var used = Self.reservedPorts.union(extraExcluded)
        for slot in slots where slot.id != ignoringSlotID {
            used.insert(slot.localPort)
        }

        let start = allowedPortRange.contains(preferred) ? preferred : allowedPortRange.lowerBound
        for candidate in start...allowedPortRange.upperBound {
            if !used.contains(candidate), ComputeDraftConfig.validatePort(candidate) == nil {
                return candidate
            }
        }
        if start > allowedPortRange.lowerBound {
            for candidate in allowedPortRange.lowerBound..<start {
                if !used.contains(candidate), ComputeDraftConfig.validatePort(candidate) == nil {
                    return candidate
                }
            }
        }
        return nil
    }

    // MARK: - Slot Creation, Selection & Idle Configuration

    @discardableResult
    public mutating func createSlot(
        id: ComputeSlotID? = nil,
        recipe: ComputeRecipe = .llm,
        accelerator: ColabAccelerator? = nil,
        accountID: String? = nil,
        preferredPort: Int? = nil,
        excludingPorts: Set<Int> = [],
        select: Bool = false
    ) -> Result<ComputeSlotRecord, ComputeMultiSlotError> {
        let resolvedID = id ?? (slots.isEmpty ? .primary : .generate())
        guard !slots.contains(where: { $0.id == resolvedID }) else {
            return .failure(.duplicateSlotID(resolvedID))
        }
        let targetPreferred = preferredPort ?? recipe.defaultLocalPort
        guard let allocatedPort = allocateLocalPort(preferred: targetPreferred, excluding: excludingPorts) else {
            return .failure(.noAvailableLocalPort)
        }
        let alias = nextDisplayAlias(for: recipe)
        let record = ComputeSlotRecord(
            id: resolvedID,
            recipe: recipe,
            accelerator: accelerator ?? recipe.defaultAccelerator,
            accountID: accountID,
            localPort: allocatedPort,
            displayAlias: alias,
            phase: .idle,
            endpoint: nil,
            activityMode: .none
        )
        slots.append(record)
        if select || selectedSlotID == nil {
            selectedSlotID = resolvedID
        }
        return .success(record)
    }

    @discardableResult
    public mutating func selectSlot(_ slotID: ComputeSlotID) -> Result<Void, ComputeMultiSlotError> {
        guard slots.contains(where: { $0.id == slotID }) else {
            return .failure(.slotNotFound(slotID))
        }
        selectedSlotID = slotID
        return .success(())
    }

    @discardableResult
    public mutating func updateSlotLocalPort(
        _ newPort: Int,
        for slotID: ComputeSlotID,
        excluding extraExcluded: Set<Int> = []
    ) -> Result<Void, ComputeMultiSlotError> {
        guard let idx = slots.firstIndex(where: { $0.id == slotID }) else {
            return .failure(.slotNotFound(slotID))
        }
        guard slots[idx].isIdle else {
            return .failure(.slotNotIdle(slotID, phase: slots[idx].phase))
        }
        if let err = validateLocalPort(newPort, for: slotID, excluding: extraExcluded) {
            return .failure(.portValidationFailed(err))
        }
        slots[idx].localPort = newPort
        return .success(())
    }

    /// Updates recipe, accelerator, account, or port on an `.idle` slot while preserving all invariants.
    @discardableResult
    public mutating func updateIdleSlotConfiguration(
        slotID: ComputeSlotID,
        recipe: ComputeRecipe? = nil,
        accelerator: ColabAccelerator? = nil,
        accountID: String?? = nil,
        explicitLocalPort: Int? = nil,
        excludingPorts: Set<Int> = []
    ) -> Result<ComputeSlotRecord, ComputeMultiSlotError> {
        guard let idx = slots.firstIndex(where: { $0.id == slotID }) else {
            return .failure(.slotNotFound(slotID))
        }
        guard slots[idx].isIdle else {
            return .failure(.slotNotIdle(slotID, phase: slots[idx].phase))
        }

        let nextRecipe = recipe ?? slots[idx].recipe
        let nextPort: Int
        if let explicit = explicitLocalPort {
            if let err = validateLocalPort(explicit, for: slotID, excluding: excludingPorts) {
                return .failure(.portValidationFailed(err))
            }
            nextPort = explicit
        } else if let recipe, recipe != slots[idx].recipe {
            guard let allocated = allocateLocalPort(
                preferred: recipe.defaultLocalPort,
                excluding: excludingPorts,
                ignoringSlotID: slotID
            ) else {
                return .failure(.noAvailableLocalPort)
            }
            nextPort = allocated
        } else {
            nextPort = slots[idx].localPort
        }

        if nextRecipe != slots[idx].recipe {
            slots[idx].displayAlias = nextDisplayAlias(for: nextRecipe, ignoringSlotID: slotID)
            slots[idx].recipe = nextRecipe
            slots[idx].accelerator = accelerator ?? nextRecipe.defaultAccelerator
        } else if let accelerator {
            slots[idx].accelerator = accelerator
        }
        if let accountUpdate = accountID {
            slots[idx].accountID = normalizedSlotToken(accountUpdate)
        }
        slots[idx].localPort = nextPort
        return .success(slots[idx])
    }

    // MARK: - Slot Lifecycle & Endpoint 1-to-1 Transitions

    @discardableResult
    public mutating func armSniper(
        slotID: ComputeSlotID,
        keepMacAwake: Bool,
        accountID: String? = nil
    ) -> Result<Void, ComputeMultiSlotError> {
        guard let idx = slots.firstIndex(where: { $0.id == slotID }) else {
            return .failure(.slotNotFound(slotID))
        }
        guard slots[idx].isIdle else {
            return .failure(.slotNotIdle(slotID, phase: slots[idx].phase))
        }
        if let account = normalizedSlotToken(accountID) {
            slots[idx].accountID = account
        }
        slots[idx].phase = .sniperActive
        slots[idx].activityMode = keepMacAwake ? .preventAppNapAndIdleSleep : .preventAppNap
        return .success(())
    }

    @discardableResult
    public mutating func beginStarting(
        slotID: ComputeSlotID,
        accountID: String? = nil,
        accelerator: ColabAccelerator? = nil
    ) -> Result<Void, ComputeMultiSlotError> {
        guard let idx = slots.firstIndex(where: { $0.id == slotID }) else {
            return .failure(.slotNotFound(slotID))
        }
        let currentPhase = slots[idx].phase
        guard currentPhase == .idle || currentPhase == .sniperActive else {
            return .failure(.invalidStateTransition(slotID: slotID, from: currentPhase, to: .starting))
        }
        if let account = normalizedSlotToken(accountID) {
            slots[idx].accountID = account
        }
        if let accelerator {
            slots[idx].accelerator = accelerator
        }
        slots[idx].phase = .starting
        if slots[idx].activityMode == .none {
            slots[idx].activityMode = .preventAppNap
        }
        return .success(())
    }

    /// Attaches a remote Colab endpoint to `slotID` with strict 1-to-1 disjointness enforcement.
    /// If the slot was holding Coding Agent ownership and transitions out of `.running`, ownership
    /// is atomically cleared and reported in the returned `ComputeCodingAgentOwnershipChange`.
    @discardableResult
    public mutating func attachEndpoint(
        _ endpoint: String,
        to slotID: ComputeSlotID,
        phase targetPhase: ComputeSlotLifecyclePhase = .running,
        accountID: String? = nil,
        accelerator: ColabAccelerator? = nil
    ) -> Result<ComputeCodingAgentOwnershipChange, ComputeMultiSlotError> {
        guard targetPhase.allowsEndpointAttachment else {
            return .failure(.invalidTargetPhaseForAttach(targetPhase))
        }
        guard let normalized = normalizedSlotToken(endpoint) else {
            return .failure(.invalidEndpoint)
        }
        guard let idx = slots.firstIndex(where: { $0.id == slotID }) else {
            return .failure(.slotNotFound(slotID))
        }
        guard slots[idx].phase != .stopping else {
            return .failure(.slotStoppingCannotAttach(slotID))
        }
        if let existing = slots[idx].endpoint, existing != normalized {
            return .failure(.slotAlreadyOwnsDifferentEndpoint(
                slotID: slotID,
                currentEndpoint: existing,
                requestedEndpoint: normalized
            ))
        }
        if let owner = ownerSlotID(forEndpoint: normalized), owner != slotID {
            return .failure(.endpointAlreadyOwned(endpoint: normalized, ownerSlotID: owner))
        }

        if let account = normalizedSlotToken(accountID) {
            slots[idx].accountID = account
        }
        if let accelerator {
            slots[idx].accelerator = accelerator
        }
        let previousPhase = slots[idx].phase
        slots[idx].endpoint = normalized
        slots[idx].phase = targetPhase
        switch targetPhase {
        case .starting, .running:
            slots[idx].activityMode = .preventAppNap
        case .parkedForShuttle:
            if previousPhase != .parkedForShuttle {
                slots[idx].activityMode = .none
            }
        case .idle, .sniperActive, .stopping:
            break
        }

        let previousOwner = codingAgentOwnerSlotID
        if targetPhase != .running && codingAgentOwnerSlotID == slotID {
            codingAgentOwnerSlotID = nil
        }
        return .success(ComputeCodingAgentOwnershipChange(
            previousOwnerSlotID: previousOwner,
            newOwnerSlotID: codingAgentOwnerSlotID
        ))
    }

    /// Parks an endpoint-bearing slot into Mode A shuttle state.
    /// Releases Coding Agent ownership ONLY if `slotID` was the current owner.
    @discardableResult
    public mutating func parkSlotForShuttle(
        slotID: ComputeSlotID,
        keepaliveActive: Bool
    ) -> Result<ComputeCodingAgentOwnershipChange, ComputeMultiSlotError> {
        guard let idx = slots.firstIndex(where: { $0.id == slotID }) else {
            return .failure(.slotNotFound(slotID))
        }
        guard slots[idx].endpoint != nil else {
            return .failure(.slotRequiresEndpoint(slotID))
        }
        let currentPhase = slots[idx].phase
        guard currentPhase == .starting || currentPhase == .running || currentPhase == .parkedForShuttle else {
            return .failure(.invalidStateTransition(slotID: slotID, from: currentPhase, to: .parkedForShuttle))
        }

        slots[idx].phase = .parkedForShuttle
        slots[idx].activityMode = keepaliveActive ? .preventAppNap : .none

        let previousOwner = codingAgentOwnerSlotID
        if codingAgentOwnerSlotID == slotID {
            codingAgentOwnerSlotID = nil
        }
        return .success(ComputeCodingAgentOwnershipChange(
            previousOwnerSlotID: previousOwner,
            newOwnerSlotID: codingAgentOwnerSlotID
        ))
    }

    /// Detaches the remote endpoint from `slotID` ONLY.
    /// No-op when `slotID` holds no endpoint (never disturbs `.sniperActive` or `.idle`).
    /// If `slotID` was in `.running`, `.parkedForShuttle`, or `.stopping`, transitions it back to `.idle`;
    /// if in `.starting` (e.g. rejected 40GB allocation retry), clears only the endpoint while remaining `.starting`.
    @discardableResult
    public mutating func detachEndpoint(from slotID: ComputeSlotID) -> ComputeSlotStopOutcome? {
        guard let idx = slots.firstIndex(where: { $0.id == slotID }) else {
            return nil
        }
        let previousPhase = slots[idx].phase
        guard let detached = slots[idx].endpoint else {
            return ComputeSlotStopOutcome(
                slotID: slotID,
                previousPhase: previousPhase,
                newPhase: previousPhase,
                detachedEndpoint: nil,
                previousCodingAgentOwnerWasThisSlot: false,
                shouldClearGlobalCodingAgentConfig: false
            )
        }
        slots[idx].endpoint = nil

        if previousPhase != .starting {
            slots[idx].phase = .idle
            slots[idx].activityMode = .none
        }

        let wasOwner = codingAgentOwnerSlotID == slotID
        if wasOwner {
            codingAgentOwnerSlotID = nil
        }

        return ComputeSlotStopOutcome(
            slotID: slotID,
            previousPhase: previousPhase,
            newPhase: slots[idx].phase,
            detachedEndpoint: detached,
            previousCodingAgentOwnerWasThisSlot: wasOwner,
            shouldClearGlobalCodingAgentConfig: wasOwner
        )
    }

    // MARK: - Single-Owner Coding Agent Binding

    /// Atomically assigns or transfers global Coding Agent ownership to a running `.llm` slot.
    /// Rejects non-LLM slots and non-running slots without mutating state.
    @discardableResult
    public mutating func claimCodingAgentOwnership(
        for slotID: ComputeSlotID
    ) -> Result<ComputeCodingAgentOwnershipChange, ComputeMultiSlotError> {
        guard let slot = slot(for: slotID) else {
            return .failure(.slotNotFound(slotID))
        }
        guard slot.recipe == .llm else {
            return .failure(.codingAgentRequiresLLMSlot(slotID, actualRecipe: slot.recipe))
        }
        guard slot.phase == .running, slot.endpoint != nil else {
            return .failure(.codingAgentRequiresRunningSlot(slotID, actualPhase: slot.phase))
        }
        let previous = codingAgentOwnerSlotID
        codingAgentOwnerSlotID = slotID
        return .success(ComputeCodingAgentOwnershipChange(
            previousOwnerSlotID: previous,
            newOwnerSlotID: codingAgentOwnerSlotID
        ))
    }

    /// Releases global Coding Agent ownership ONLY if `slotID` currently holds it.
    /// Releasing a non-owner slot is a strict no-op (`shouldClearGlobalCodingAgentConfig == false`).
    @discardableResult
    public mutating func releaseCodingAgentOwnership(for slotID: ComputeSlotID) -> ComputeCodingAgentOwnershipChange {
        let previous = codingAgentOwnerSlotID
        if codingAgentOwnerSlotID == slotID {
            codingAgentOwnerSlotID = nil
        }
        return ComputeCodingAgentOwnershipChange(
            previousOwnerSlotID: previous,
            newOwnerSlotID: codingAgentOwnerSlotID
        )
    }

    // MARK: - Scoped Stop / Cancel Isolation & Idle-Only Close

    /// Initiates a scoped stop/cancel for `slotID` ONLY.
    /// Never modifies sibling slots; signals `shouldClearGlobalCodingAgentConfig == true` ONLY if `slotID` owned Coding Agent.
    @discardableResult
    public mutating func beginStop(slotID: ComputeSlotID) -> Result<ComputeSlotStopOutcome, ComputeMultiSlotError> {
        guard let idx = slots.firstIndex(where: { $0.id == slotID }) else {
            return .failure(.slotNotFound(slotID))
        }
        let previousPhase = slots[idx].phase
        let wasOwner = codingAgentOwnerSlotID == slotID
        if wasOwner {
            codingAgentOwnerSlotID = nil
        }

        switch previousPhase {
        case .idle:
            return .success(ComputeSlotStopOutcome(
                slotID: slotID,
                previousPhase: .idle,
                newPhase: .idle,
                detachedEndpoint: nil,
                previousCodingAgentOwnerWasThisSlot: false,
                shouldClearGlobalCodingAgentConfig: false
            ))
        case .sniperActive:
            slots[idx].phase = .idle
            slots[idx].activityMode = .none
            return .success(ComputeSlotStopOutcome(
                slotID: slotID,
                previousPhase: .sniperActive,
                newPhase: .idle,
                detachedEndpoint: nil,
                previousCodingAgentOwnerWasThisSlot: wasOwner,
                shouldClearGlobalCodingAgentConfig: wasOwner
            ))
        case .starting, .running, .parkedForShuttle, .stopping:
            slots[idx].phase = .stopping
            slots[idx].activityMode = slots[idx].endpoint != nil ? .preventAppNap : .none
            return .success(ComputeSlotStopOutcome(
                slotID: slotID,
                previousPhase: previousPhase,
                newPhase: .stopping,
                detachedEndpoint: nil,
                previousCodingAgentOwnerWasThisSlot: wasOwner,
                shouldClearGlobalCodingAgentConfig: wasOwner
            ))
        }
    }

    /// Completes a scoped stop/cancel for `slotID`, detaching its endpoint and returning it to `.idle`.
    /// Never alters any sibling slot or another slot's Coding Agent ownership.
    @discardableResult
    public mutating func completeStop(slotID: ComputeSlotID) -> Result<ComputeSlotStopOutcome, ComputeMultiSlotError> {
        guard let idx = slots.firstIndex(where: { $0.id == slotID }) else {
            return .failure(.slotNotFound(slotID))
        }
        let previousPhase = slots[idx].phase
        let detached = slots[idx].endpoint
        slots[idx].endpoint = nil
        slots[idx].phase = .idle
        slots[idx].activityMode = .none

        let wasOwner = codingAgentOwnerSlotID == slotID
        if wasOwner {
            codingAgentOwnerSlotID = nil
        }
        return .success(ComputeSlotStopOutcome(
            slotID: slotID,
            previousPhase: previousPhase,
            newPhase: .idle,
            detachedEndpoint: detached,
            previousCodingAgentOwnerWasThisSlot: wasOwner,
            shouldClearGlobalCodingAgentConfig: wasOwner
        ))
    }

    /// Closes an `.idle` slot. Fail-closed: strictly forbidden while running, starting, parked, stopping, or sniper-active.
    @discardableResult
    public mutating func closeIdleSlot(
        _ slotID: ComputeSlotID,
        preserveAtLeastOne: Bool = false
    ) -> Result<Void, ComputeMultiSlotError> {
        guard let idx = slots.firstIndex(where: { $0.id == slotID }) else {
            return .failure(.slotNotFound(slotID))
        }
        guard slots[idx].isIdle else {
            return .failure(.cannotCloseNonIdleSlot(slotID, phase: slots[idx].phase))
        }
        if preserveAtLeastOne && slots.count <= 1 {
            return .failure(.cannotCloseLastSlot(slotID))
        }
        slots.remove(at: idx)
        if selectedSlotID == slotID {
            if slots.isEmpty {
                selectedSlotID = nil
            } else {
                selectedSlotID = slots[min(idx, slots.count - 1)].id
            }
        }
        return .success(())
    }

    // MARK: - Per-Account Billing Aggregation & Burn-Rate Calibration Gate

    /// All slots bound to `accountID` that currently hold a live billed Colab VM endpoint.
    public func activeBillingSlots(forAccount accountID: String) -> [ComputeSlotRecord] {
        guard let normalized = normalizedSlotToken(accountID) else { return [] }
        return slots.filter { $0.accountID == normalized && $0.isBillingRemoteVM }
    }

    public func activeBillingSlotCount(forAccount accountID: String) -> Int {
        activeBillingSlots(forAccount: accountID).count
    }

    /// Account-wide active-lease check covering ALL slots bound to `accountID` (not only the selected slot).
    public func hasActiveBillingSlot(forAccount accountID: String) -> Bool {
        activeBillingSlotCount(forAccount: accountID) > 0
    }

    /// Returns `true` iff any slot bound to `accountID` is busy (starting, running, parked, stopping, or sniper-active).
    public func hasBusySlot(forAccount accountID: String) -> Bool {
        guard let normalized = normalizedSlotToken(accountID) else { return false }
        return slots.contains { $0.accountID == normalized && $0.isBusy }
    }

    /// Single-card burn-rate calibration is permitted ONLY when exactly 1 active running slot is billing
    /// on `accountID` AND (when provided) the remote control plane reports `observedActiveAssignments == 1`.
    public func shouldAllowSingleCardBurnRateCalibration(
        forAccount accountID: String,
        observedActiveAssignments: Int? = nil
    ) -> Bool {
        let billingSlots = activeBillingSlots(forAccount: accountID)
        guard billingSlots.count == 1, billingSlots[0].phase == .running else {
            return false
        }
        if let observed = observedActiveAssignments, observed != 1 {
            return false
        }
        return true
    }

    /// Aggregates burn rate, incremental CU consumption, and balance-floor alerting across all active slots
    /// sharing `accountID`. Disables single-card calibrated burn-rate overrides whenever >1 slot shares `accountID`.
    public func evaluateAccountBillingAggregate(
        forAccount accountID: String,
        usageSnapshot: ComputeUsageSnapshot?,
        fallbackBalanceCU: Double? = nil,
        balanceFloorCU: Double,
        slotIncrementalCostsCU: [ComputeSlotID: Double] = [:],
        slotBurnRatesCUPerHour: [ComputeSlotID: Double] = [:],
        measuredBurnRate: MeasuredBurnRateSnapshot? = nil
    ) -> ComputeAccountBillingAggregate {
        let normalizedAccount = normalizedSlotToken(accountID) ?? ""
        let billingSlots = activeBillingSlots(forAccount: normalizedAccount)
        let allowsCalibration = shouldAllowSingleCardBurnRateCalibration(
            forAccount: normalizedAccount,
            observedActiveAssignments: usageSnapshot?.activeAssignments
        )

        var totalBurnRate = 0.0
        var totalIncrementalCost = 0.0
        for slot in billingSlots {
            let slotRate: Double
            if let explicit = slotBurnRatesCUPerHour[slot.id], explicit.isFinite, explicit > 0 {
                slotRate = explicit
            } else if allowsCalibration {
                slotRate = MeasuredBurnRateSnapshot.effectiveRateCUPerHour(
                    for: slot.accelerator,
                    measured: measuredBurnRate
                )
            } else {
                slotRate = slot.accelerator.estimatedCUPerHour
            }
            totalBurnRate += nonNegativeFiniteDouble(slotRate)
            totalIncrementalCost += nonNegativeFiniteDouble(slotIncrementalCostsCU[slot.id] ?? 0.0)
        }

        let rawBaseline = usageSnapshot?.balanceCU ?? fallbackBalanceCU
        let baseline = rawBaseline.flatMap { $0.isFinite ? max(0.0, $0) : nil }
        let remaining = baseline.map { max(0.0, $0 - totalIncrementalCost) }
        let clampedFloor = nonNegativeFiniteDouble(balanceFloorCU)
        let floorTriggered: Bool = if clampedFloor > 0, !billingSlots.isEmpty, let rem = remaining {
            rem <= clampedFloor
        } else {
            false
        }
        let remainingHours: Double? = if let rem = remaining, totalBurnRate > 0 {
            rem / totalBurnRate
        } else {
            nil
        }

        return ComputeAccountBillingAggregate(
            accountID: normalizedAccount,
            activeBillingSlotIDs: billingSlots.map(\.id),
            allowsSingleCardBurnRateCalibration: allowsCalibration,
            totalEstimatedBurnRateCUPerHour: totalBurnRate,
            totalIncrementalCostCU: totalIncrementalCost,
            baselineBalanceCU: baseline,
            estimatedRemainingBalanceCU: remaining,
            balanceFloorCU: clampedFloor,
            isBalanceFloorAlertTriggered: floorTriggered,
            estimatedRemainingHours: remainingHours
        )
    }

    // MARK: - Max-Level SystemActivityAssertionMode Aggregation

    /// Pure reducer returning the highest-severity sleep/App-Nap assertion mode across any sequence of modes.
    public static func aggregateSystemActivityMode(
        _ modes: some Sequence<SystemActivityAssertionMode>
    ) -> SystemActivityAssertionMode {
        modes.reduce(.none) { best, candidate in
            candidate.severityRank > best.severityRank ? candidate : best
        }
    }

    /// Computes a single slot's desired system activity assertion mode from its pipeline and sniper states.
    public static func slotActivityMode(
        pipelineState: ColabPipelineMachine.State,
        sniperActivityMode: SystemActivityAssertionMode
    ) -> SystemActivityAssertionMode {
        if sniperActivityMode == .preventAppNapAndIdleSleep {
            return .preventAppNapAndIdleSleep
        }
        if pipelineState.isBilling {
            return .preventAppNap
        }
        if case .parkedForShuttle(_, let keepaliveActive, _) = pipelineState, keepaliveActive {
            return .preventAppNap
        }
        if sniperActivityMode == .preventAppNap {
            return .preventAppNap
        }
        return .none
    }

    /// Updates the sleep/App-Nap assertion mode for a specific slot (idle slots are clamped to `.none`).
    @discardableResult
    public mutating func updateSlotActivityMode(
        _ mode: SystemActivityAssertionMode,
        for slotID: ComputeSlotID
    ) -> Result<Void, ComputeMultiSlotError> {
        guard let idx = slots.firstIndex(where: { $0.id == slotID }) else {
            return .failure(.slotNotFound(slotID))
        }
        slots[idx].activityMode = slots[idx].isIdle ? .none : mode
        return .success(())
    }

    /// Highest-severity `SystemActivityAssertionMode` required across all slots.
    public var aggregatedSystemActivityMode: SystemActivityAssertionMode {
        Self.aggregateSystemActivityMode(slots.map(\.activityMode))
    }

    // MARK: - Persisted State Restoration

    /// Restores persisted multi-slot leases and armed snipers while enforcing endpoint disjointness
    /// and local-port mutual exclusion (auto-remapping colliding ports without dropping live GPU leases).
    @discardableResult
    public mutating func restoreFromPersistedState(_ persisted: ComputePersistedState) -> ComputeSlotRestoreReport {
        let descriptorsBySlot = Dictionary(
            persisted.slotDescriptors.map { ($0.slotID, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var restoredLeaseSlots: [ComputeSlotID] = []
        var restoredSniperSlots: [ComputeSlotID] = []
        var remappedPorts: [ComputeSlotID: Int] = [:]
        var skippedEndpoints: [String] = []

        for lease in persisted.activeRunLeases where lease.isValid {
            guard ownerSlotID(forEndpoint: lease.endpoint) == nil,
                  slot(for: lease.slotID) == nil
            else {
                skippedEndpoints.append(lease.endpoint)
                continue
            }

            let created = createSlot(
                id: lease.slotID,
                recipe: lease.recipe,
                accelerator: lease.accelerator,
                accountID: lease.accountID,
                preferredPort: lease.localPort
            )
            guard case .success(let record) = created else {
                skippedEndpoints.append(lease.endpoint)
                continue
            }
            if record.localPort != lease.localPort {
                remappedPorts[lease.slotID] = record.localPort
            }

            let targetPhase: ComputeSlotLifecyclePhase
            switch lease.shuttleState {
            case .parkedKeepalive, .detachedOffline:
                targetPhase = .parkedForShuttle
            case .active, .none:
                targetPhase = .starting
            }
            _ = attachEndpoint(
                lease.endpoint,
                to: lease.slotID,
                phase: targetPhase,
                accountID: lease.accountID,
                accelerator: lease.accelerator
            )
            if targetPhase == .parkedForShuttle {
                _ = updateSlotActivityMode(
                    lease.shuttleState == .parkedKeepalive ? .preventAppNap : .none,
                    for: lease.slotID
                )
            }
            restoredLeaseSlots.append(lease.slotID)
        }

        for (slotID, sniper) in persisted.armedSnipersBySlot.sorted(by: { $0.key.rawValue < $1.key.rawValue }) where sniper.isValid {
            guard slot(for: slotID) == nil else { continue }
            let descriptor = descriptorsBySlot[slotID]
            let recipe = descriptor?.draftConfig.recipe ?? persisted.draftConfig.recipe
            let preferredPort = descriptor?.draftConfig.localPort ?? recipe.defaultLocalPort
            let accelerator = sniper.candidates.first?.accelerator ?? descriptor?.draftConfig.accelerator ?? recipe.defaultAccelerator
            let created = createSlot(
                id: slotID,
                recipe: recipe,
                accelerator: accelerator,
                accountID: descriptor?.accountID,
                preferredPort: preferredPort
            )
            guard case .success(let record) = created else { continue }
            if record.localPort != preferredPort {
                remappedPorts[slotID] = record.localPort
            }
            _ = armSniper(slotID: slotID, keepMacAwake: sniper.keepMacAwake, accountID: descriptor?.accountID)
            restoredSniperSlots.append(slotID)
        }

        for descriptor in persisted.slotDescriptors where slot(for: descriptor.slotID) == nil {
            let created = createSlot(
                id: descriptor.slotID,
                recipe: descriptor.draftConfig.recipe,
                accelerator: descriptor.draftConfig.accelerator,
                accountID: descriptor.accountID,
                preferredPort: descriptor.draftConfig.localPort
            )
            if case .success(let record) = created, record.localPort != descriptor.draftConfig.localPort {
                remappedPorts[descriptor.slotID] = record.localPort
            }
        }

        if let preferredSelected = persisted.selectedSlotID,
           slot(for: preferredSelected) != nil {
            selectedSlotID = preferredSelected
        } else if selectedSlotID == nil {
            selectedSlotID = slots.first?.id
        }

        return ComputeSlotRestoreReport(
            restoredLeaseSlotIDs: restoredLeaseSlots,
            restoredSniperSlotIDs: restoredSniperSlots,
            remappedPortsBySlotID: remappedPorts,
            skippedLeaseEndpoints: skippedEndpoints
        )
    }
}

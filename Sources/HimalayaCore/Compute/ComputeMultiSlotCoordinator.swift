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
    case invalidPendingAllocation
    case slotAlreadyOwnsEndpoint(slotID: ComputeSlotID, currentEndpoint: String)
    case pendingAllocationSessionAlreadyReserved(sessionName: String, ownerSlotID: ComputeSlotID)
    case slotCannotReservePendingAllocation(ComputeSlotID, phase: ComputeSlotLifecyclePhase)
}

/// Pure reservation record held by a slot while `allocateSession` (or its cancellation teardown) is in flight,
/// before any remote endpoint is attached. Prevents concurrent account session scans from auto-recovering the
/// newly allocated VM onto an idle sibling slot (`PendingAllocationPreventsSiblingHijack`).
public struct PendingAllocationReservation: Sendable, Equatable, Hashable {
    public let slotID: ComputeSlotID
    public let accountID: String
    public let sessionName: String

    public init(slotID: ComputeSlotID, accountID: String, sessionName: String) {
        self.slotID = slotID
        self.accountID = accountID
        self.sessionName = sessionName
    }
}

/// Ordered launch-eligibility funding tier for `ComputeAccountLoadProfile` ranking.
public enum ComputeAccountLaunchFundingTier: Int, Sendable, Equatable, Hashable, Comparable {
    /// Non-expired and verified above `balanceFloorCU` (or `balanceCU > 0` when floor is disabled).
    case funded = 0
    /// Non-expired with unsynced (`nil`) balance.
    case unknownBalance = 1
    /// Non-expired with known balance equal to 0 or at/below `balanceFloorCU`.
    case insufficientBalance = 2
    /// Account OAuth credentials are expired.
    case expired = 3

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// Pure, deterministic account-load and funding profile used to rank Google accounts for
/// `+ New Slot` smart default selection and HTTP 412 best-alternate-account CTA recommendations.
public struct ComputeAccountLoadProfile: Sendable, Equatable, Hashable, Identifiable {
    public let accountID: String
    public let isExpired: Bool
    public let balanceCU: Double?
    public let balanceFloorCU: Double
    public let activeBillingSlots: Int
    public let pendingOrSnipingSlots: Int
    public let externalActiveSessions: Int

    public var id: String { accountID }

    public init(
        accountID: String,
        isExpired: Bool,
        balanceCU: Double?,
        balanceFloorCU: Double,
        activeBillingSlots: Int,
        pendingOrSnipingSlots: Int,
        externalActiveSessions: Int
    ) {
        self.accountID = accountID
        self.isExpired = isExpired
        self.balanceCU = balanceCU.flatMap { $0.isFinite ? max(0.0, $0) : nil }
        self.balanceFloorCU = nonNegativeFiniteDouble(balanceFloorCU)
        self.activeBillingSlots = max(0, activeBillingSlots)
        self.pendingOrSnipingSlots = max(0, pendingOrSnipingSlots)
        self.externalActiveSessions = max(0, externalActiveSessions)
    }

    /// Total concurrent sessions/load attributed to this account (local billing + pending/sniping + external).
    public var totalSessionLoad: Int {
        activeBillingSlots + pendingOrSnipingSlots + externalActiveSessions
    }

    /// True iff this account has zero local billing, pending/sniping, or external sessions.
    public var isTrulyIdle: Bool {
        totalSessionLoad == 0
    }

    /// True iff the account has known balance strictly above `balanceFloorCU` (or `> 0` when floor is disabled).
    public var isAboveBalanceFloor: Bool {
        guard let balanceCU else { return false }
        return balanceFloorCU > 0.0 ? (balanceCU > balanceFloorCU) : (balanceCU > 0.0)
    }

    /// Funding and authorization tier used as the primary deterministic ranking key.
    public var fundingTier: ComputeAccountLaunchFundingTier {
        if isExpired { return .expired }
        guard balanceCU != nil else { return .unknownBalance }
        return isAboveBalanceFloor ? .funded : .insufficientBalance
    }

    /// True iff non-expired and verified above balance floor (or `balanceCU > 0` when floor disabled).
    public var isEligibleForLaunch: Bool {
        fundingTier == .funded
    }

    /// Strict weak ordering ranking candidate launch accounts deterministically:
    /// 1. Non-expired & above balance floor (or `balanceCU > 0` when floor disabled),
    /// 2. Zero active/pending/external sessions (truly idle accounts first),
    /// 3. Fewest total sessions/load,
    /// 4. Highest balance CU descending,
    /// 5. Deterministic tie-break (`accountID` ascending).
    public static func ranksBefore(_ lhs: ComputeAccountLoadProfile, _ rhs: ComputeAccountLoadProfile) -> Bool {
        if lhs.fundingTier != rhs.fundingTier {
            return lhs.fundingTier < rhs.fundingTier
        }
        if lhs.isTrulyIdle != rhs.isTrulyIdle {
            return lhs.isTrulyIdle && !rhs.isTrulyIdle
        }
        if lhs.totalSessionLoad != rhs.totalSessionLoad {
            return lhs.totalSessionLoad < rhs.totalSessionLoad
        }
        let lhsBalance = lhs.balanceCU ?? -1.0
        let rhsBalance = rhs.balanceCU ?? -1.0
        if lhsBalance != rhsBalance {
            return lhsBalance > rhsBalance
        }
        return lhs.accountID < rhs.accountID
    }
}

/// Deterministically ranks candidate account load profiles for `+ New Slot` smart selection
/// and HTTP 412 best-alternate-account recommendations.
public func rankAlternateAccountsForLaunch(
    _ profiles: [ComputeAccountLoadProfile],
    excludingAccountID: String? = nil,
    includeExpired: Bool = true
) -> [ComputeAccountLoadProfile] {
    let filtered = profiles.filter { profile in
        if let excludingAccountID, profile.accountID == excludingAccountID {
            return false
        }
        if !includeExpired && profile.isExpired {
            return false
        }
        return true
    }
    return filtered.sorted(by: ComputeAccountLoadProfile.ranksBefore)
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

/// Pure, deterministic, `Sendable` coordinator enforcing all 7 multi-slot invariants:
/// 1. 1-to-1 endpoint ownership disjointness and managed-endpoint exclusion for external orphan views.
/// 2. Local port mutual exclusion across all active/pending/armed slots with deterministic auto-increment skipping reserved ports (`8080`).
/// 3. Single-owner global Coding Agent binding (at most 1 running LLM slot; non-owner stop never clears global config).
/// 4. Per-account billing aggregation and fail-closed single-card burn-rate calibration gating.
/// 5. Max-level `SystemActivityAssertionMode` aggregation across slots.
/// 6. Scoped slot lifecycle, deduplicated aliases, fail-closed idle-only close, and strict stop/cancel sibling isolation.
/// 7. `PendingAllocationDisjoint` & `PendingAllocationPreventsSiblingHijack` (fail-closed auto-recovery guard while allocations are in flight).
public struct ComputeMultiSlotCoordinator: Sendable, Equatable, Hashable {
    /// Himalaya reserved compute ports that must never be allocated to any slot.
    public static let reservedPorts: Set<Int> = [ComputeDraftConfig.forbiddenColabRuntimePort]

    public static let defaultAllowedPortRange: ClosedRange<Int> =
        ComputeDraftConfig.minAllowedPort...ComputeDraftConfig.maxAllowedPort

    public let allowedPortRange: ClosedRange<Int>
    public private(set) var slots: [ComputeSlotRecord]
    public private(set) var codingAgentOwnerSlotID: ComputeSlotID?
    public private(set) var selectedSlotID: ComputeSlotID?
    public private(set) var pendingAllocationsBySlot: [ComputeSlotID: PendingAllocationReservation]

    public init(allowedPortRange: ClosedRange<Int> = ComputeMultiSlotCoordinator.defaultAllowedPortRange) {
        let lower = max(ComputeDraftConfig.minAllowedPort, min(ComputeDraftConfig.maxAllowedPort, allowedPortRange.lowerBound))
        let upper = max(ComputeDraftConfig.minAllowedPort, min(ComputeDraftConfig.maxAllowedPort, allowedPortRange.upperBound))
        self.allowedPortRange = lower <= upper ? (lower...upper) : Self.defaultAllowedPortRange
        self.slots = []
        self.codingAgentOwnerSlotID = nil
        self.selectedSlotID = nil
        self.pendingAllocationsBySlot = [:]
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

    /// Excludes every `ColabServerSession` whose endpoint is currently managed by any slot
    /// or whose `sessionName` is reserved by an active `PendingAllocationReservation`.
    public func filterUnmanagedExternalSessions(_ sessions: [ColabServerSession]) -> [ColabServerSession] {
        let managed = managedEndpoints
        return sessions.filter { session in
            guard let normalized = normalizedSlotToken(session.endpoint),
                  !managed.contains(normalized)
            else { return false }
            if let sessionName = session.sessionName,
               isSessionNamePendingAllocation(sessionName) {
                return false
            }
            return true
        }
    }

    public func canCloseSlot(_ slotID: ComputeSlotID, preserveAtLeastOne: Bool = false) -> Bool {
        guard let slot = slot(for: slotID), slot.isIdle, pendingAllocationsBySlot[slotID] == nil else { return false }
        if preserveAtLeastOne && slots.count <= 1 { return false }
        return true
    }

    // MARK: - Pending Allocation Reservation Queries & Mutations

    public func pendingAllocation(for slotID: ComputeSlotID) -> PendingAllocationReservation? {
        pendingAllocationsBySlot[slotID]
    }

    public func pendingAllocationOwnerSlotID(forSessionName sessionName: String) -> ComputeSlotID? {
        guard let normalized = normalizedSlotToken(sessionName) else { return nil }
        return pendingAllocationsBySlot.values.first(where: { $0.sessionName == normalized })?.slotID
    }

    public func isSessionNamePendingAllocation(_ sessionName: String) -> Bool {
        pendingAllocationOwnerSlotID(forSessionName: sessionName) != nil
    }

    public func hasPendingAllocation(forAccount accountID: String) -> Bool {
        guard let normalized = normalizedSlotToken(accountID) else { return false }
        return pendingAllocationsBySlot.values.contains { $0.accountID == normalized }
    }

    /// Fail-closed gate deciding whether an unmanaged Himalaya-owned server session discovered during
    /// account refresh may be auto-recovered onto an idle slot.
    /// Returns `false` whenever `endpoint`/`accountID` is blank, `endpoint` is already owned by any slot,
    /// `sessionName` is reserved by a pending allocation, or any slot currently holds a pending allocation
    /// on `accountID`.
    public func canAutoRecoverSession(
        sessionName: String?,
        endpoint: String,
        accountID: String
    ) -> Bool {
        guard let normalizedEndpoint = normalizedSlotToken(endpoint),
              let normalizedAccount = normalizedSlotToken(accountID)
        else {
            return false
        }
        if ownerSlotID(forEndpoint: normalizedEndpoint) != nil {
            return false
        }
        if let rawSessionName = sessionName,
           let normalizedSession = normalizedSlotToken(rawSessionName),
           isSessionNamePendingAllocation(normalizedSession) {
            return false
        }
        if hasPendingAllocation(forAccount: normalizedAccount) {
            return false
        }
        return true
    }

    /// Reserves a pending allocation for `slotID` while `allocateSession` is in flight before endpoint attachment.
    /// Fail-closed: rejects unknown slots, non-`.starting` slots, slots already holding an endpoint, invalid tokens,
    /// or session names already reserved by another slot (`PendingAllocationDisjoint`).
    @discardableResult
    public mutating func reservePendingAllocation(
        slotID: ComputeSlotID,
        accountID: String,
        sessionName: String
    ) -> Result<PendingAllocationReservation, ComputeMultiSlotError> {
        guard let normalizedAccount = normalizedSlotToken(accountID),
              let normalizedSession = normalizedSlotToken(sessionName)
        else {
            return .failure(.invalidPendingAllocation)
        }
        guard let idx = slots.firstIndex(where: { $0.id == slotID }) else {
            return .failure(.slotNotFound(slotID))
        }
        if let currentEndpoint = slots[idx].endpoint {
            return .failure(.slotAlreadyOwnsEndpoint(slotID: slotID, currentEndpoint: currentEndpoint))
        }
        guard slots[idx].phase == .starting else {
            return .failure(.slotCannotReservePendingAllocation(slotID, phase: slots[idx].phase))
        }
        if let existingOwner = pendingAllocationOwnerSlotID(forSessionName: normalizedSession),
           existingOwner != slotID {
            return .failure(.pendingAllocationSessionAlreadyReserved(
                sessionName: normalizedSession,
                ownerSlotID: existingOwner
            ))
        }
        slots[idx].accountID = normalizedAccount
        let reservation = PendingAllocationReservation(
            slotID: slotID,
            accountID: normalizedAccount,
            sessionName: normalizedSession
        )
        pendingAllocationsBySlot[slotID] = reservation
        return .success(reservation)
    }

    /// Clears any pending-allocation reservation held by `slotID`. Idempotent and isolated to `slotID`.
    /// If `slotID` is in `.stopping` with no attached endpoint, releases its App Nap assertion once cleared.
    @discardableResult
    public mutating func clearPendingAllocation(slotID: ComputeSlotID) -> PendingAllocationReservation? {
        let removed = pendingAllocationsBySlot.removeValue(forKey: slotID)
        if removed != nil,
           let idx = slots.firstIndex(where: { $0.id == slotID }),
           slots[idx].phase == .stopping,
           slots[idx].endpoint == nil {
            slots[idx].activityMode = .none
        }
        return removed
    }

    /// Verifies all multi-slot coordinator structural invariants, including `EndpointDisjoint`,
    /// `LocalPortDisjoint` (skipping reserved port `8080`), `CodingAgentSingleOwner`, `selectedSlotID`
    /// consistency, `PendingAllocationDisjoint` (disjoint session names and zero stale reservations on
    /// endpoint-bearing/closed/idle/sniper/running/parked slots), and max-level activity mode aggregation.
    public func invariantsHold() -> Bool {
        var seenSlotIDs = Set<ComputeSlotID>()
        var seenEndpoints = Set<String>()
        var seenPorts = Set<Int>()
        for rec in slots {
            guard seenSlotIDs.insert(rec.id).inserted else { return false }
            if let ep = rec.endpoint {
                guard normalizedSlotToken(ep) == ep,
                      seenEndpoints.insert(ep).inserted
                else { return false }
            }
            if rec.phase.forbidsEndpoint && rec.endpoint != nil { return false }
            if rec.phase.requiresEndpoint && rec.endpoint == nil { return false }
            guard allowedPortRange.contains(rec.localPort),
                  !Self.reservedPorts.contains(rec.localPort),
                  ComputeDraftConfig.validatePort(rec.localPort) == nil,
                  seenPorts.insert(rec.localPort).inserted
            else { return false }
            if rec.isIdle && rec.activityMode != .none { return false }
        }

        if let ownerID = codingAgentOwnerSlotID {
            guard let owner = slot(for: ownerID),
                  owner.recipe == .llm,
                  owner.phase == .running,
                  owner.endpoint != nil
            else { return false }
        }

        if let sel = selectedSlotID {
            guard slot(for: sel) != nil else { return false }
        } else if !slots.isEmpty {
            return false
        }

        // PendingAllocationDisjoint:
        // - Every reservation belongs to an existing slot in `.starting` or `.stopping` with NO attached endpoint,
        //   aligned with that slot's `accountID`.
        // - No two slots reserve the same session name.
        var seenPendingSessionNames = Set<String>()
        for (keySlotID, reservation) in pendingAllocationsBySlot {
            guard reservation.slotID == keySlotID,
                  normalizedSlotToken(reservation.accountID) == reservation.accountID,
                  normalizedSlotToken(reservation.sessionName) == reservation.sessionName,
                  let rec = slot(for: keySlotID),
                  rec.endpoint == nil,
                  rec.accountID == reservation.accountID,
                  (rec.phase == .starting || rec.phase == .stopping),
                  seenPendingSessionNames.insert(reservation.sessionName).inserted
            else { return false }
        }

        let expectedMaxMode = Self.aggregateSystemActivityMode(slots.map(\.activityMode))
        guard aggregatedSystemActivityMode == expectedMaxMode else { return false }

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
        pendingAllocationsBySlot.removeValue(forKey: slotID)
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
            pendingAllocationsBySlot.removeValue(forKey: slotID)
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
            pendingAllocationsBySlot.removeValue(forKey: slotID)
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
            pendingAllocationsBySlot.removeValue(forKey: slotID)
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
            slots[idx].activityMode = (slots[idx].endpoint != nil || pendingAllocationsBySlot[slotID] != nil) ? .preventAppNap : .none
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
        pendingAllocationsBySlot.removeValue(forKey: slotID)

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
        guard slots[idx].isIdle, pendingAllocationsBySlot[slotID] == nil else {
            return .failure(.cannotCloseNonIdleSlot(slotID, phase: slots[idx].phase))
        }
        if preserveAtLeastOne && slots.count <= 1 {
            return .failure(.cannotCloseLastSlot(slotID))
        }
        slots.remove(at: idx)
        pendingAllocationsBySlot.removeValue(forKey: slotID)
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

    /// Returns `true` iff any slot bound to `accountID` is busy (starting, running, parked, stopping, or sniper-active)
    /// or currently holds a pending allocation reservation on `accountID`.
    public func hasBusySlot(forAccount accountID: String) -> Bool {
        guard let normalized = normalizedSlotToken(accountID) else { return false }
        return slots.contains { $0.accountID == normalized && $0.isBusy }
            || hasPendingAllocation(forAccount: normalized)
    }

    /// Count of distinct non-billing slots on `accountID` currently starting/allocating (including pending
    /// reservations) or actively sniping.
    public func pendingOrSnipingSlotCount(forAccount accountID: String) -> Int {
        guard let normalized = normalizedSlotToken(accountID) else { return 0 }
        var counted = Set<ComputeSlotID>()
        for slot in slots where slot.accountID == normalized && !slot.isBillingRemoteVM {
            if slot.phase == .starting || slot.phase == .sniperActive {
                counted.insert(slot.id)
            }
        }
        for (slotID, reservation) in pendingAllocationsBySlot where reservation.accountID == normalized {
            counted.insert(slotID)
        }
        return counted.count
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

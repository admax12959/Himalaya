// MARK: - 1. ComputePreflightCheckMachine

/// Overall readiness summary rendered at the top of the Configuration & Credentials center.
public enum ComputePreflightReadinessSummary: Sendable, Equatable, Hashable {
    case checking(completedCount: Int, totalCount: Int)
    case hasProblems(problemItems: [ComputeCheckItemID])
    case incompleteUnchecked(uncheckedCount: Int)
    case allReady

    public var isAllReady: Bool {
        self == .allReady
    }
}

/// Fail-closed parallel fan-out diagnostic check machine for the 7 Configuration Center items.
///
/// Key invariants:
/// 1. **Fail-closed initialization**: Required items start `.unchecked` (never `.passed`); optional
///    `.cfToken` starts `.optionalUnset` when not configured.
/// 2. **Anti-vacuous green**: `.allReady` is returned ONLY when EVERY applicable item is `.passed`
///    and ZERO items are `.unchecked`, `.checking`, or `.failed`. `.optionalUnset` never triggers false green.
/// 3. **Parallel fan-out & bounded 10s liveness**: `.startCheckAll` dispatches all applicable items concurrently
///    under one `probeGeneration` (`inFlightItems: Set<ComputeCheckItemID>`), keeping wall-clock time bounded by
///    `max(t_i)` (`<= 10s`) instead of `sum(t_i)`. Each in-flight item independently transitions `.checking -> .failed(.timeout)`.
/// 4. **Monotonic `probeGeneration` & invalidation liveness**: Stale completion/timeout callbacks from superseded
///    or invalidated items/runs are dropped as no-ops (`[]`); invalidating the last in-flight item bumps
///    `probeGeneration` and ALWAYS emits `.cancelAllCheckTasks` so no probe task leaks.
public struct ComputePreflightCheckMachine: Sendable, Equatable, Hashable {
    public static let perItemTimeoutSeconds: Int = 10

    public enum Event: Sendable, Equatable, Hashable {
        case startCheckAll(hasCloudflareToken: Bool)
        case itemCompleted(generation: UInt64, item: ComputeCheckItemID, status: ComputeCheckStatus)
        case itemTimedOut(generation: UInt64, item: ComputeCheckItemID)
        case invalidate(item: ComputeCheckItemID, hasCloudflareToken: Bool)
        case cancelCheckAll
        case reset(hasCloudflareToken: Bool)
    }

    public enum Effect: Sendable, Equatable, Hashable {
        case runCheckItem(generation: UInt64, item: ComputeCheckItemID, timeoutSeconds: Int)
        case cancelAllCheckTasks
    }

    public private(set) var statuses: [ComputeCheckItemID: ComputeCheckStatus]
    public private(set) var probeGeneration: UInt64
    public private(set) var inFlightItems: Set<ComputeCheckItemID>

    /// Backward-compatible projection of the first currently checking item (canonical case order).
    public var activeItem: ComputeCheckItemID? {
        ComputeCheckItemID.allCases.first { inFlightItems.contains($0) }
    }

    /// Backward-compatible projection: parallel fan-out dispatches all applicable items immediately, leaving no queued items.
    public var pendingQueue: [ComputeCheckItemID] {
        []
    }

    public init(hasCloudflareToken: Bool = false) {
        self.statuses = Self.initialStatuses(hasCloudflareToken: hasCloudflareToken)
        self.probeGeneration = 0
        self.inFlightItems = []
    }

    public static func initialStatuses(hasCloudflareToken: Bool) -> [ComputeCheckItemID: ComputeCheckStatus] {
        var map: [ComputeCheckItemID: ComputeCheckStatus] = [:]
        for item in ComputeCheckItemID.allCases {
            if item == .cfToken && !hasCloudflareToken {
                map[item] = .optionalUnset
            } else {
                map[item] = .unchecked
            }
        }
        return map
    }

    public var isChecking: Bool {
        !inFlightItems.isEmpty
    }

    public func status(for item: ComputeCheckItemID) -> ComputeCheckStatus {
        statuses[item] ?? (item.isOptional ? .optionalUnset : .unchecked)
    }

    /// Computes the fail-closed readiness summary across all 7 items.
    public var readinessSummary: ComputePreflightReadinessSummary {
        let applicable = ComputeCheckItemID.allCases.filter { status(for: $0) != .optionalUnset }

        if isChecking {
            let completed = applicable.filter {
                let st = status(for: $0)
                return st != .unchecked && st != .checking
            }.count
            return .checking(completedCount: completed, totalCount: applicable.count)
        }

        let problems = applicable.filter { status(for: $0).isFailed }
        if !problems.isEmpty {
            return .hasProblems(problemItems: problems)
        }

        let unchecked = applicable.filter { status(for: $0).isUnchecked }.count
        if unchecked > 0 {
            return .incompleteUnchecked(uncheckedCount: unchecked)
        }

        // Anti-vacuous guard: all applicable items must explicitly be `.passed` and non-empty.
        if !applicable.isEmpty && applicable.allSatisfy({ status(for: $0).isPassed }) {
            return .allReady
        }
        return .incompleteUnchecked(uncheckedCount: applicable.count)
    }

    private mutating func bumpGeneration() -> UInt64 {
        var next = probeGeneration &+ 1
        if next == 0 { next = 1 }
        probeGeneration = next
        return next
    }

    public mutating func transition(_ event: Event) -> [Effect] {
        switch event {
        case .startCheckAll(let hasCloudflareToken):
            guard !isChecking else { return [] }
            let gen = bumpGeneration()
            statuses = Self.initialStatuses(hasCloudflareToken: hasCloudflareToken)
            let items = ComputeCheckItemID.allCases.filter { status(for: $0) != .optionalUnset }
            guard !items.isEmpty else {
                inFlightItems = []
                return []
            }
            inFlightItems = Set(items)
            for item in items {
                statuses[item] = .checking
            }
            return items.map {
                .runCheckItem(generation: gen, item: $0, timeoutSeconds: Self.perItemTimeoutSeconds)
            }

        case .itemCompleted(let gen, let item, let reportedStatus):
            guard gen == probeGeneration, inFlightItems.contains(item) else {
                return []
            }
            // Fail-closed: a completed check result cannot stay `.checking` or regress `.unchecked`;
            // optionalUnset is only valid for optional items.
            let sanitized: ComputeCheckStatus
            switch reportedStatus {
            case .passed:
                sanitized = .passed
            case .failed(let kind):
                sanitized = .failed(kind)
            case .optionalUnset where item.isOptional:
                sanitized = .optionalUnset
            case .unchecked, .checking, .optionalUnset:
                sanitized = .failed(.unavailable)
            }
            statuses[item] = sanitized
            inFlightItems.remove(item)
            return []

        case .itemTimedOut(let gen, let item):
            guard gen == probeGeneration, inFlightItems.contains(item) else {
                return []
            }
            statuses[item] = .failed(.timeout)
            inFlightItems.remove(item)
            return []

        case .invalidate(let item, let hasCloudflareToken):
            let resetStatus: ComputeCheckStatus = (item == .cfToken && !hasCloudflareToken) ? .optionalUnset : .unchecked
            statuses[item] = resetStatus
            if inFlightItems.remove(item) != nil {
                if inFlightItems.isEmpty {
                    // When invalidating the last running check item, bump generation and explicitly cancel tasks.
                    _ = bumpGeneration()
                    return [.cancelAllCheckTasks]
                }
            }
            return []

        case .cancelCheckAll:
            guard isChecking else { return [] }
            _ = bumpGeneration()
            for item in inFlightItems where statuses[item] == .checking {
                statuses[item] = .unchecked
            }
            inFlightItems = []
            return [.cancelAllCheckTasks]

        case .reset(let hasCloudflareToken):
            let wasChecking = isChecking
            _ = bumpGeneration()
            statuses = Self.initialStatuses(hasCloudflareToken: hasCloudflareToken)
            inFlightItems = []
            return wasChecking ? [.cancelAllCheckTasks] : []
        }
    }
}

// MARK: - 2. OrphanInstancesBannerMachine

/// Presentation phase of the orthogonal external-billing banner above the stage card.
public enum OrphanBannerPhase: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case hidden
    case collapsed
    case expanded
    /// 1.2s hitstop confirmation once all external instances have been cleared.
    case settled
    /// Fail-closed state when scanning remote sessions failed or network is offline; NEVER collapses to `.hidden`.
    case scanFailed
}

/// Lifecycle phase of a single external billing instance row inside the orphan banner.
public enum OrphanRowPhase: Sendable, Equatable, Hashable {
    case idle
    case confirmingStop(generation: UInt64)
    case verifyingStop
    case stopped
    case unverifiedStop
    case attaching

    public var isConfirmingStop: Bool {
        if case .confirmingStop = self { return true }
        return false
    }

    public var isAttaching: Bool {
        self == .attaching
    }
}

/// Bulk stop confirmation state for stopping 2+ external instances at once.
/// Carries the exact target snapshot armed at confirmation time to prevent TOCTOU kills of newly appeared GPUs.
public enum OrphanBulkStopState: Sendable, Equatable, Hashable {
    case idle
    case confirming(generation: UInt64, targetEndpoints: Set<String> = [])

    public var isConfirming: Bool {
        if case .confirming = self { return true }
        return false
    }

    public var targetEndpoints: Set<String> {
        if case .confirming(_, let targets) = self { return targets }
        return []
    }
}

/// Explicit `Sendable` FSM governing the external-billing banner and its per-instance actions.
///
/// Key formal invariants (Carbon #16 Red Line 5, mirrored in `specs/HimalayaMachines.tla` and proven by BFS):
/// 1. **Attach/Stop mutual exclusion**: Whenever ANY row is in `.attaching`, ALL `armStop`, `confirmStop`,
///    `retryStop`, `armStopAll`, `confirmStopAll`, and additional `requestAttach` events are strictly rejected (`[]`).
/// 2. **Bulk-arm & confirming cleanup on attach**: Entering `.attaching` on an `.idle` row IMMEDIATELY
///    clears `bulkStop` to `.idle` and cancels any other row's `.confirmingStop` back to `.idle`, so
///    `.attaching` NEVER coexists with `bulkStop == .confirming` or any `.confirmingStop` row.
/// 3. **Safe `confirmingStop -> idle -> attaching` supersede**: Clicking Attach on a row currently in
///    `.confirmingStop` legally resets it to `.idle` (invalidating the 3s confirm timer) before entering
///    `.attaching`, avoiding a 3-second UI freeze while rejecting `.verifyingStop`/`.stopped`/`.unverifiedStop`/`.attaching`.
/// 4. **3-second Coyote confirmation & monotonic generation**: Two-step stop confirmation expires after
///    `confirmCoyoteMs` (3000ms); stale expiry generations are strictly ignored.
/// 5. **Fail-closed scan failure & restart-recovery surfacing**: `.scanFailed` keeps the banner visibly in
///    `.scanFailed` and NEVER collapses to `.hidden`; detaching a restart-recovery session surfaces the still-billing
///    endpoint into `endpoints` as `.idle` with `bannerPhase = .expanded`.
public struct OrphanInstancesBannerMachine: Sendable, Equatable, Hashable {
    public static let confirmCoyoteMs: Int = 3_000
    public static let settledBannerHoldMs: Int = 1_200

    public enum Event: Sendable, Equatable, Hashable {
        case sessionsRefreshed(endpoints: [String])
        case scanFailed
        case toggleExpanded
        case settledHoldExpired
        /// Generation-scoped settled dismissal so an older settled timer cannot dismiss a newer settled banner.
        case settledHoldExpiredForGeneration(generation: UInt64)

        case armStop(endpoint: String)
        case confirmStopExpired(endpoint: String, generation: UInt64)
        case cancelStopConfirm(endpoint: String)
        case confirmStop(endpoint: String)
        case retryStop(endpoint: String)
        case stopVerified(endpoint: String, generation: UInt64? = nil)
        case stopUnverified(endpoint: String, generation: UInt64? = nil)
        case removeStoppedRow(endpoint: String, generation: UInt64? = nil)

        case armStopAll
        case bulkStopExpired(generation: UInt64)
        case confirmStopAll

        case requestAttach(endpoint: String, pipelineBusy: Bool)
        case attachSucceeded(endpoint: String, generation: UInt64? = nil)
        case attachCancelledOrFailed(endpoint: String, generation: UInt64? = nil)
        /// Surfaces a detached session (e.g. canceled `.appRestartRecovery` that wasn't originally in `endpoints`)
        /// into the external billing banner as `.idle` and expands the banner so billing stays visible.
        case surfaceDetachedSession(endpoint: String)
        case accountSignedOut
    }

    public enum Effect: Sendable, Equatable, Hashable {
        case scheduleRowConfirmExpiry(endpoint: String, generation: UInt64, delayMs: Int)
        case cancelRowConfirmExpiry(endpoint: String)
        case scheduleBulkConfirmExpiry(generation: UInt64, delayMs: Int)
        case stopExternalSession(endpoint: String)
        case startPipelineExternalTakeover(endpoint: String)
        case scheduleSettledDismiss(delayMs: Int)
    }

    public private(set) var bannerPhase: OrphanBannerPhase
    public private(set) var endpoints: [String]
    public private(set) var rowPhases: [String: OrphanRowPhase]
    public private(set) var bulkStop: OrphanBulkStopState
    public private(set) var nextGeneration: UInt64
    public private(set) var stopGenerations: [String: UInt64]
    public private(set) var attachGeneration: UInt64
    public private(set) var settledGeneration: UInt64

    public init(
        bannerPhase: OrphanBannerPhase = .hidden,
        endpoints: [String] = [],
        rowPhases: [String: OrphanRowPhase] = [:],
        bulkStop: OrphanBulkStopState = .idle,
        nextGeneration: UInt64 = 1,
        stopGenerations: [String: UInt64] = [:],
        attachGeneration: UInt64 = 0,
        settledGeneration: UInt64 = 0
    ) {
        self.bannerPhase = bannerPhase
        self.endpoints = endpoints
        self.rowPhases = rowPhases
        self.bulkStop = bulkStop
        self.nextGeneration = nextGeneration == 0 ? 1 : nextGeneration
        self.stopGenerations = stopGenerations
        self.attachGeneration = rowPhases.values.contains(where: { $0.isAttaching }) ? attachGeneration : 0
        self.settledGeneration = bannerPhase == .settled ? settledGeneration : 0
    }

    /// `true` iff at least one external row is currently attaching.
    public var isAnyRowAttaching: Bool {
        rowPhases.values.contains { $0.isAttaching }
    }

    public var attachingEndpoint: String? {
        endpoints.first { rowPhases[$0] == .attaching }
    }

    public func rowPhase(for endpoint: String) -> OrphanRowPhase? {
        rowPhases[endpoint]
    }

    public func activeStopGeneration(for endpoint: String) -> UInt64? {
        stopGenerations[endpoint]
    }

    private mutating func allocateGeneration() -> UInt64 {
        let current = nextGeneration == 0 ? 1 : nextGeneration
        var next = current &+ 1
        if next == 0 { next = 1 }
        nextGeneration = next
        return current
    }

    private mutating func enterSettledBanner() -> [Effect] {
        bannerPhase = .settled
        settledGeneration = allocateGeneration()
        return [.scheduleSettledDismiss(delayMs: Self.settledBannerHoldMs)]
    }

    public mutating func transition(_ event: Event) -> [Effect] {
        switch event {
        case .accountSignedOut:
            bannerPhase = .hidden
            endpoints = []
            rowPhases = [:]
            bulkStop = .idle
            stopGenerations = [:]
            attachGeneration = 0
            settledGeneration = 0
            return []

        case .scanFailed:
            bannerPhase = .scanFailed
            bulkStop = .idle
            settledGeneration = 0
            return []

        case .sessionsRefreshed(let incoming):
            let previousEndpoints = endpoints
            // Deduplicate preserving order
            var unique: [String] = []
            var seen = Set<String>()
            for ep in incoming where !ep.isEmpty && !seen.contains(ep) {
                seen.insert(ep)
                unique.append(ep)
            }
            var nextRows: [String: OrphanRowPhase] = [:]
            var nextStopGens: [String: UInt64] = [:]
            for ep in unique {
                let phase = rowPhases[ep] ?? .idle
                nextRows[ep] = phase
                if (phase == .verifyingStop || phase == .stopped), let g = stopGenerations[ep] {
                    nextStopGens[ep] = g
                }
            }
            endpoints = unique
            rowPhases = nextRows
            stopGenerations = nextStopGens
            if !isAnyRowAttaching {
                attachGeneration = 0
            }
            // Anti-TOCTOU: invalidate bulkStop confirmation whenever the visible endpoint list changed,
            // fewer than 2 eligible rows remain, or any row is attaching.
            if unique != previousEndpoints || eligibleForBulkStopCount < 2 || isAnyRowAttaching {
                bulkStop = .idle
            }
            if unique.isEmpty {
                if bannerPhase == .collapsed || bannerPhase == .expanded {
                    return enterSettledBanner()
                } else if bannerPhase == .scanFailed {
                    bannerPhase = .hidden
                    settledGeneration = 0
                }
            } else {
                if bannerPhase == .hidden || bannerPhase == .settled || bannerPhase == .scanFailed {
                    bannerPhase = .collapsed
                    settledGeneration = 0
                }
            }
            return []

        case .toggleExpanded:
            switch bannerPhase {
            case .collapsed:
                bannerPhase = .expanded
            case .expanded:
                bannerPhase = .collapsed
            case .hidden, .settled, .scanFailed:
                break
            }
            return []

        case .settledHoldExpired:
            if bannerPhase == .settled {
                bannerPhase = .hidden
                settledGeneration = 0
            }
            return []

        case .settledHoldExpiredForGeneration(let gen):
            guard bannerPhase == .settled, settledGeneration != 0, gen == settledGeneration else {
                return []
            }
            bannerPhase = .hidden
            settledGeneration = 0
            return []

        // MARK: Per-Row Stop Flow (locked when ANY row is attaching)
        case .armStop(let endpoint):
            guard !isAnyRowAttaching, rowPhases[endpoint] == .idle else {
                return []
            }
            let gen = allocateGeneration()
            rowPhases[endpoint] = .confirmingStop(generation: gen)
            return [.scheduleRowConfirmExpiry(endpoint: endpoint, generation: gen, delayMs: Self.confirmCoyoteMs)]

        case .confirmStopExpired(let endpoint, let gen):
            guard case .confirmingStop(let activeGen) = rowPhases[endpoint], activeGen == gen else {
                return []
            }
            rowPhases[endpoint] = .idle
            return []

        case .cancelStopConfirm(let endpoint):
            guard case .confirmingStop = rowPhases[endpoint] else {
                return []
            }
            rowPhases[endpoint] = .idle
            return []

        case .confirmStop(let endpoint):
            guard !isAnyRowAttaching, case .confirmingStop = rowPhases[endpoint] else {
                return []
            }
            let stopGen = allocateGeneration()
            rowPhases[endpoint] = .verifyingStop
            stopGenerations[endpoint] = stopGen
            if eligibleForBulkStopCount < 2 {
                bulkStop = .idle
            }
            return [.stopExternalSession(endpoint: endpoint)]

        case .retryStop(let endpoint):
            guard !isAnyRowAttaching, rowPhases[endpoint] == .unverifiedStop else {
                return []
            }
            let stopGen = allocateGeneration()
            rowPhases[endpoint] = .verifyingStop
            stopGenerations[endpoint] = stopGen
            return [.stopExternalSession(endpoint: endpoint)]

        case .stopVerified(let endpoint, let generation):
            guard rowPhases[endpoint] == .verifyingStop else {
                return []
            }
            if let generation, stopGenerations[endpoint] != generation {
                return []
            }
            rowPhases[endpoint] = .stopped
            return []

        case .stopUnverified(let endpoint, let generation):
            guard rowPhases[endpoint] == .verifyingStop else {
                return []
            }
            if let generation, stopGenerations[endpoint] != generation {
                return []
            }
            rowPhases[endpoint] = .unverifiedStop
            stopGenerations.removeValue(forKey: endpoint)
            return []

        case .removeStoppedRow(let endpoint, let generation):
            guard rowPhases[endpoint] == .stopped else {
                return []
            }
            if let generation, stopGenerations[endpoint] != generation {
                return []
            }
            endpoints.removeAll { $0 == endpoint }
            rowPhases.removeValue(forKey: endpoint)
            stopGenerations.removeValue(forKey: endpoint)
            if eligibleForBulkStopCount < 2 {
                bulkStop = .idle
            }
            if endpoints.isEmpty && bannerPhase != .hidden && bannerPhase != .scanFailed {
                return enterSettledBanner()
            }
            return []

        // MARK: Bulk Stop Flow (locked when ANY row is attaching)
        case .armStopAll:
            let eligibleTargets = Set(eligibleForBulkStopEndpoints)
            guard !isAnyRowAttaching, endpoints.count > 1, eligibleTargets.count > 1 else {
                return []
            }
            let gen = allocateGeneration()
            bulkStop = .confirming(generation: gen, targetEndpoints: eligibleTargets)
            return [.scheduleBulkConfirmExpiry(generation: gen, delayMs: Self.confirmCoyoteMs)]

        case .bulkStopExpired(let gen):
            guard case .confirming(let activeGen, _) = bulkStop, activeGen == gen else {
                return []
            }
            bulkStop = .idle
            return []

        case .confirmStopAll:
            guard !isAnyRowAttaching, case .confirming(_, let targetSnapshot) = bulkStop else {
                return []
            }
            bulkStop = .idle
            let allowedTargets: Set<String> = targetSnapshot.isEmpty ? Set(endpoints) : targetSnapshot
            var effects: [Effect] = []
            for ep in endpoints where allowedTargets.contains(ep) {
                if let phase = rowPhases[ep], phase == .idle || phase.isConfirmingStop {
                    let stopGen = allocateGeneration()
                    rowPhases[ep] = .verifyingStop
                    stopGenerations[ep] = stopGen
                    effects.append(.stopExternalSession(endpoint: ep))
                }
            }
            return effects

        // MARK: External Takeover (strict mutex + legal confirmingStop -> idle -> attaching reset)
        case .requestAttach(let endpoint, let pipelineBusy):
            guard !pipelineBusy, !isAnyRowAttaching, let currentPhase = rowPhases[endpoint] else {
                return []
            }
            var effects: [Effect] = []
            switch currentPhase {
            case .idle:
                break
            case .confirmingStop:
                // Legally reset confirmingStop -> idle first (canceling its 3s timer) so Attach never freezes for 3s.
                rowPhases[endpoint] = .idle
                effects.append(.cancelRowConfirmExpiry(endpoint: endpoint))
            case .verifyingStop, .stopped, .unverifiedStop, .attaching:
                return []
            }
            // Clear bulk armed state and any other row's confirmingStop state immediately
            bulkStop = .idle
            for ep in endpoints where ep != endpoint {
                if rowPhases[ep]?.isConfirmingStop == true {
                    rowPhases[ep] = .idle
                    effects.append(.cancelRowConfirmExpiry(endpoint: ep))
                }
            }
            attachGeneration = allocateGeneration()
            rowPhases[endpoint] = .attaching
            effects.append(.startPipelineExternalTakeover(endpoint: endpoint))
            return effects

        case .attachSucceeded(let endpoint, let generation):
            guard rowPhases[endpoint] == .attaching else {
                return []
            }
            if let generation, (attachGeneration == 0 || generation != attachGeneration) {
                return []
            }
            attachGeneration = 0
            endpoints.removeAll { $0 == endpoint }
            rowPhases.removeValue(forKey: endpoint)
            stopGenerations.removeValue(forKey: endpoint)
            if endpoints.isEmpty && bannerPhase != .hidden && bannerPhase != .scanFailed {
                return enterSettledBanner()
            }
            return []

        case .attachCancelledOrFailed(let endpoint, let generation):
            guard rowPhases[endpoint] == .attaching else {
                return []
            }
            if let generation, (attachGeneration == 0 || generation != attachGeneration) {
                return []
            }
            attachGeneration = 0
            rowPhases[endpoint] = .idle
            if bannerPhase == .collapsed {
                bannerPhase = .expanded
            }
            return []

        case .surfaceDetachedSession(let endpoint):
            guard !endpoint.isEmpty else { return [] }
            if rowPhases[endpoint] == nil {
                endpoints.append(endpoint)
                rowPhases[endpoint] = .idle
                // Endpoint list changed; clear any armed bulk stop to prevent TOCTOU.
                bulkStop = .idle
            } else if rowPhases[endpoint] == .attaching {
                attachGeneration = 0
                rowPhases[endpoint] = .idle
            }
            if bannerPhase != .scanFailed {
                bannerPhase = .expanded
                settledGeneration = 0
            }
            return []
        }
    }

    private var eligibleForBulkStopEndpoints: [String] {
        endpoints.filter { ep in
            guard let phase = rowPhases[ep] else { return false }
            return phase == .idle || phase.isConfirmingStop
        }
    }

    private var eligibleForBulkStopCount: Int {
        eligibleForBulkStopEndpoints.count
    }
}

// MARK: - 3. ComputeStageUXMachine

/// Discrete width hysteresis zone centered on 600pt (`±7pt` deadband `[593, 607)`).
public enum ComputeWidthZone: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case below593
    case hysteresisBand
    case above607

    public static let compactEnterThresholdPt: Double = 593.0
    public static let compactExitThresholdPt: Double = 607.0

    public static func classify(_ contentWidth: Double) -> ComputeWidthZone {
        if contentWidth < compactEnterThresholdPt {
            return .below593
        }
        if contentWidth >= compactExitThresholdPt {
            return .above607
        }
        return .hysteresisBand
    }
}

/// Interactive tokens in the V9 sentence composer + running health & coding agent popovers.
public enum ComputePopoverToken: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case gpu
    case model
    case drive
    case port
    case cloudflare
    case idleTimeout
    case shutdownAction
    case connectionHealth
    case codingAgents
}

/// Explicit popover hover/linger phase with 180ms Coyote Time.
public enum ComputePopoverPhase: Sendable, Equatable, Hashable {
    case closed
    case open(token: ComputePopoverToken)
    case lingering(token: ComputePopoverToken, generation: UInt64)

    public var activeToken: ComputePopoverToken? {
        switch self {
        case .closed:
            return nil
        case .open(let token), .lingering(let token, _):
            return token
        }
    }

    public var isVisible: Bool {
        activeToken != nil
    }
}

/// Explicit balance hovercard phase with 350ms open delay and 180ms leave Coyote Time.
public enum ComputeBalanceHoverPhase: Sendable, Equatable, Hashable {
    case hidden
    case pendingOpen(generation: UInt64)
    case visible
    case lingering(generation: UInt64)

    public var isVisible: Bool {
        switch self {
        case .visible, .lingering:
            return true
        case .hidden, .pendingOpen:
            return false
        }
    }
}

/// Explicit transient hitstop confirmation phase (220ms load-preset flash, 2s receipt, 1.2s copy).
public enum ComputeHitstopPhase: Sendable, Equatable, Hashable {
    case none
    case presetLoadedFlash(generation: UInt64)
    case receiptHold(generation: UInt64)
    case copiedConfirmation(generation: UInt64)

    public var isPresetFlashActive: Bool {
        if case .presetLoadedFlash = self { return true }
        return false
    }

    public var isReceiptHoldActive: Bool {
        if case .receiptHold = self { return true }
        return false
    }

    public var isCopyConfirmed: Bool {
        if case .copiedConfirmation = self { return true }
        return false
    }
}

/// Unified pure interaction-feel FSM for the Compute stage surface.
///
/// Centralizes all V9 timings and hysteresis contracts:
/// - Popover leave Coyote Time: `180ms`
/// - Balance hovercard open delay: `350ms` (leave Coyote: `180ms`)
/// - Content width breakpoint hysteresis: `600pt ±7pt` (`< 593pt` compact, `>= 607pt` regular)
/// - Recent-run load highlight hitstop: `220ms`
/// - Shutdown receipt hold hitstop: `2000ms`
/// - Copy-address confirmation hitstop: `1200ms`
public struct ComputeStageUXMachine: Sendable, Equatable, Hashable {
    public static let popoverCoyoteMs: Int = 180
    public static let balanceHoverDelayMs: Int = 350
    public static let balanceLeaveCoyoteMs: Int = 180
    public static let loadPresetFlashHitstopMs: Int = 220
    public static let receiptHitstopMs: Int = 2_000
    public static let copyConfirmHitstopMs: Int = 1_200
    public static let portInputDebounceMs: Int = 300

    public enum Event: Sendable, Equatable, Hashable {
        // Width hysteresis
        case widthZoneChanged(ComputeWidthZone)

        // Popover 180ms coyote
        case openPopover(ComputePopoverToken)
        case pointerEnteredPopoverOrAnchor(ComputePopoverToken)
        case pointerLeftPopoverAndAnchor
        case popoverLingerExpired(generation: UInt64)
        case closePopover

        // Balance hovercard 350ms open + 180ms leave
        case balancePointerEntered
        case balanceHoverDelayExpired(generation: UInt64)
        case balancePointerLeft
        case balanceLeaveLingerExpired(generation: UInt64)
        case dismissBalanceHover

        // Hitstop confirmations
        case triggerPresetLoadedFlash
        case triggerReceiptHold
        case triggerCopiedConfirmation
        case hitstopExpired(generation: UInt64)
        case clearHitstop

        // Cleanup
        case disappear
    }

    public enum Effect: Sendable, Equatable, Hashable {
        case schedulePopoverClose(generation: UInt64, delayMs: Int)
        case cancelPopoverTimer
        case scheduleBalanceHoverOpen(generation: UInt64, delayMs: Int)
        case scheduleBalanceHoverClose(generation: UInt64, delayMs: Int)
        case cancelBalanceHoverTimer
        case scheduleHitstopExpiry(generation: UInt64, delayMs: Int)
        case cancelHitstopTimer
    }

    public private(set) var isCompactLayout: Bool
    public private(set) var popoverPhase: ComputePopoverPhase
    public private(set) var balanceHoverPhase: ComputeBalanceHoverPhase
    public private(set) var hitstopPhase: ComputeHitstopPhase
    public private(set) var nextGeneration: UInt64

    public init(
        isCompactLayout: Bool = false,
        popoverPhase: ComputePopoverPhase = .closed,
        balanceHoverPhase: ComputeBalanceHoverPhase = .hidden,
        hitstopPhase: ComputeHitstopPhase = .none,
        nextGeneration: UInt64 = 1
    ) {
        self.isCompactLayout = isCompactLayout
        self.popoverPhase = popoverPhase
        self.balanceHoverPhase = balanceHoverPhase
        self.hitstopPhase = hitstopPhase
        self.nextGeneration = nextGeneration == 0 ? 1 : nextGeneration
    }

    private mutating func allocateGeneration() -> UInt64 {
        let current = nextGeneration == 0 ? 1 : nextGeneration
        var next = current &+ 1
        if next == 0 { next = 1 }
        nextGeneration = next
        return current
    }

    public mutating func transition(_ event: Event) -> [Effect] {
        switch event {
        // MARK: Width hysteresis (600pt ±7pt)
        case .widthZoneChanged(let zone):
            switch zone {
            case .below593:
                isCompactLayout = true
            case .above607:
                isCompactLayout = false
            case .hysteresisBand:
                // Never thrash inside [593, 607)
                break
            }
            return []

        // MARK: Popover 180ms Coyote
        case .openPopover(let token):
            var effects: [Effect] = [.cancelPopoverTimer]
            if balanceHoverPhase != .hidden {
                balanceHoverPhase = .hidden
                effects.append(.cancelBalanceHoverTimer)
            }
            if popoverPhase.activeToken == token {
                popoverPhase = .closed
            } else {
                popoverPhase = .open(token: token)
            }
            return effects

        case .pointerEnteredPopoverOrAnchor(let token):
            if case .lingering(let activeToken, _) = popoverPhase, activeToken == token {
                popoverPhase = .open(token: token)
                return [.cancelPopoverTimer]
            }
            return []

        case .pointerLeftPopoverAndAnchor:
            guard case .open(let token) = popoverPhase else { return [] }
            let gen = allocateGeneration()
            popoverPhase = .lingering(token: token, generation: gen)
            return [.schedulePopoverClose(generation: gen, delayMs: Self.popoverCoyoteMs)]

        case .popoverLingerExpired(let gen):
            guard case .lingering(_, let activeGen) = popoverPhase, activeGen == gen else {
                return []
            }
            popoverPhase = .closed
            return []

        case .closePopover:
            guard popoverPhase != .closed else { return [] }
            popoverPhase = .closed
            return [.cancelPopoverTimer]

        // MARK: Balance Hovercard (350ms open, 180ms leave; symmetric mutex with popoverPhase)
        case .balancePointerEntered:
            guard !popoverPhase.isVisible else { return [] }
            switch balanceHoverPhase {
            case .hidden:
                let gen = allocateGeneration()
                balanceHoverPhase = .pendingOpen(generation: gen)
                return [.scheduleBalanceHoverOpen(generation: gen, delayMs: Self.balanceHoverDelayMs)]
            case .lingering:
                balanceHoverPhase = .visible
                return [.cancelBalanceHoverTimer]
            case .pendingOpen, .visible:
                return []
            }

        case .balanceHoverDelayExpired(let gen):
            guard case .pendingOpen(let activeGen) = balanceHoverPhase, activeGen == gen else {
                return []
            }
            if popoverPhase.isVisible {
                balanceHoverPhase = .hidden
                return [.cancelBalanceHoverTimer]
            }
            balanceHoverPhase = .visible
            return []

        case .balancePointerLeft:
            switch balanceHoverPhase {
            case .pendingOpen:
                balanceHoverPhase = .hidden
                return [.cancelBalanceHoverTimer]
            case .visible:
                let gen = allocateGeneration()
                balanceHoverPhase = .lingering(generation: gen)
                return [.scheduleBalanceHoverClose(generation: gen, delayMs: Self.balanceLeaveCoyoteMs)]
            case .hidden, .lingering:
                return []
            }

        case .balanceLeaveLingerExpired(let gen):
            guard case .lingering(let activeGen) = balanceHoverPhase, activeGen == gen else {
                return []
            }
            balanceHoverPhase = .hidden
            return []

        case .dismissBalanceHover:
            guard balanceHoverPhase != .hidden else { return [] }
            balanceHoverPhase = .hidden
            return [.cancelBalanceHoverTimer]

        // MARK: Hitstops (220ms flash, 2s receipt, 1.2s copy)
        case .triggerPresetLoadedFlash:
            let gen = allocateGeneration()
            hitstopPhase = .presetLoadedFlash(generation: gen)
            return [.cancelHitstopTimer, .scheduleHitstopExpiry(generation: gen, delayMs: Self.loadPresetFlashHitstopMs)]

        case .triggerReceiptHold:
            let gen = allocateGeneration()
            hitstopPhase = .receiptHold(generation: gen)
            return [.cancelHitstopTimer, .scheduleHitstopExpiry(generation: gen, delayMs: Self.receiptHitstopMs)]

        case .triggerCopiedConfirmation:
            let gen = allocateGeneration()
            hitstopPhase = .copiedConfirmation(generation: gen)
            return [.cancelHitstopTimer, .scheduleHitstopExpiry(generation: gen, delayMs: Self.copyConfirmHitstopMs)]

        case .hitstopExpired(let gen):
            switch hitstopPhase {
            case .presetLoadedFlash(let activeGen) where activeGen == gen,
                 .receiptHold(let activeGen) where activeGen == gen,
                 .copiedConfirmation(let activeGen) where activeGen == gen:
                hitstopPhase = .none
                return []
            default:
                return []
            }

        case .clearHitstop:
            guard hitstopPhase != .none else { return [] }
            hitstopPhase = .none
            return [.cancelHitstopTimer]

        // MARK: Disappear cleanup
        case .disappear:
            var effects: [Effect] = []
            if popoverPhase != .closed {
                popoverPhase = .closed
                effects.append(.cancelPopoverTimer)
            }
            if balanceHoverPhase != .hidden {
                balanceHoverPhase = .hidden
                effects.append(.cancelBalanceHoverTimer)
            }
            if hitstopPhase != .none {
                hitstopPhase = .none
                effects.append(.cancelHitstopTimer)
            }
            return effects
        }
    }
}

// MARK: - 4. ComputeAutoRetryMachine

/// Orthogonal bounded finite state machine governing periodic GPU allocation auto-retry
/// after transient pre-billing failures (e.g. 503 out-of-capacity, 412 allocation refused, 80GB pool miss).
///
/// Key invariants:
/// 1. **Bounded liveness**: Caps consecutive auto-retries at `maxAttempts` (default 30), terminating cleanly
///    in `.exhausted` and always accepting `.cancel` back to `.idle`.
/// 2. **Monotonic `generation` linearizability**: Stale 1Hz ticks or superseded failure callbacks are dropped as no-ops (`[]`).
/// 3. **Zero orphan billing**: Strictly orthogonal to `ColabPipelineMachine`; never triggers while billing or on `.stopUnverified`.
public struct ComputeAutoRetryMachine: Sendable, Equatable, Hashable {
    public static let defaultMaxAttempts: Int = 30

    public enum State: Sendable, Equatable, Hashable {
        case idle
        case waiting(generation: UInt64, attempt: Int, maxAttempts: Int, intervalSeconds: Int, remainingSeconds: Int)
        case attempting(generation: UInt64, attempt: Int, maxAttempts: Int, intervalSeconds: Int)
        case exhausted(attempts: Int)

        public var isActive: Bool {
            switch self {
            case .waiting, .attempting:
                return true
            case .idle, .exhausted:
                return false
            }
        }

        public var isWaiting: Bool {
            if case .waiting = self { return true }
            return false
        }

        public var isAttempting: Bool {
            if case .attempting = self { return true }
            return false
        }

        public var activeGeneration: UInt64? {
            switch self {
            case .waiting(let gen, _, _, _, _), .attempting(let gen, _, _, _):
                return gen
            case .idle, .exhausted:
                return nil
            }
        }

        public var remainingSeconds: Int {
            if case .waiting(_, _, _, _, let remaining) = self {
                return remaining
            }
            return 0
        }

        public var currentAttempt: Int {
            switch self {
            case .waiting(_, let attempt, _, _, _), .attempting(_, let attempt, _, _):
                return attempt
            case .exhausted(let attempts):
                return attempts
            case .idle:
                return 0
            }
        }

        public var maxAttempts: Int {
            switch self {
            case .waiting(_, _, let max, _, _), .attempting(_, _, let max, _):
                return max
            case .idle, .exhausted:
                return ComputeAutoRetryMachine.defaultMaxAttempts
            }
        }

        public var intervalSeconds: Int? {
            switch self {
            case .waiting(_, _, _, let interval, _), .attempting(_, _, _, let interval):
                return interval
            case .idle, .exhausted:
                return nil
            }
        }
    }

    public enum Event: Sendable, Equatable, Hashable {
        case start(intervalSeconds: Int, maxAttempts: Int = ComputeAutoRetryMachine.defaultMaxAttempts)
        case updateInterval(intervalSeconds: Int)
        case tick(generation: UInt64)
        case triggerNow
        case retryableFailureOccurred
        case nonRetryableOutcomeOrAllocated
        case cancel
    }

    public enum Effect: Sendable, Equatable, Hashable {
        case startCountdownTimer(generation: UInt64)
        case cancelCountdownTimer
        case triggerRetryLaunch(generation: UInt64, attempt: Int)
    }

    public private(set) var state: State
    public private(set) var nextGeneration: UInt64

    public init(state: State = .idle, nextGeneration: UInt64 = 1) {
        self.state = state
        let minNext: UInt64
        if let active = state.activeGeneration {
            minNext = active &+ 1 == 0 ? 1 : active &+ 1
        } else {
            minNext = 1
        }
        self.nextGeneration = max(nextGeneration == 0 ? 1 : nextGeneration, minNext)
    }

    private mutating func allocateGeneration() -> UInt64 {
        let current = nextGeneration == 0 ? 1 : nextGeneration
        var next = current &+ 1
        if next == 0 { next = 1 }
        nextGeneration = next
        return current
    }

    private static func clampedInterval(_ seconds: Int) -> Int {
        max(5, min(3_600, seconds))
    }

    private static func clampedMaxAttempts(_ attempts: Int) -> Int {
        max(1, min(120, attempts))
    }

    public mutating func transition(_ event: Event) -> [Effect] {
        switch (state, event) {
        case (_, .start(let rawInterval, let rawMax)):
            let interval = Self.clampedInterval(rawInterval)
            let maxAttempts = Self.clampedMaxAttempts(rawMax)
            let gen = allocateGeneration()
            state = .waiting(
                generation: gen,
                attempt: 1,
                maxAttempts: maxAttempts,
                intervalSeconds: interval,
                remainingSeconds: interval
            )
            return [.cancelCountdownTimer, .startCountdownTimer(generation: gen)]

        case (.waiting(_, let attempt, let maxAttempts, _, let remaining), .updateInterval(let rawInterval)):
            let interval = Self.clampedInterval(rawInterval)
            let nextRemaining = min(remaining, interval)
            let gen = allocateGeneration()
            state = .waiting(
                generation: gen,
                attempt: attempt,
                maxAttempts: maxAttempts,
                intervalSeconds: interval,
                remainingSeconds: nextRemaining
            )
            return [.cancelCountdownTimer, .startCountdownTimer(generation: gen)]

        case (.attempting(let gen, let attempt, let maxAttempts, _), .updateInterval(let rawInterval)):
            let interval = Self.clampedInterval(rawInterval)
            state = .attempting(
                generation: gen,
                attempt: attempt,
                maxAttempts: maxAttempts,
                intervalSeconds: interval
            )
            return []

        case (.waiting(let activeGen, let attempt, let maxAttempts, let interval, let remaining), .tick(let gen)):
            guard gen == activeGen else { return [] }
            if remaining > 1 {
                state = .waiting(
                    generation: activeGen,
                    attempt: attempt,
                    maxAttempts: maxAttempts,
                    intervalSeconds: interval,
                    remainingSeconds: remaining - 1
                )
                return []
            } else {
                let launchGen = allocateGeneration()
                state = .attempting(
                    generation: launchGen,
                    attempt: attempt,
                    maxAttempts: maxAttempts,
                    intervalSeconds: interval
                )
                return [
                    .cancelCountdownTimer,
                    .triggerRetryLaunch(generation: launchGen, attempt: attempt)
                ]
            }

        case (.waiting(_, let attempt, let maxAttempts, let interval, _), .triggerNow):
            let launchGen = allocateGeneration()
            state = .attempting(
                generation: launchGen,
                attempt: attempt,
                maxAttempts: maxAttempts,
                intervalSeconds: interval
            )
            return [
                .cancelCountdownTimer,
                .triggerRetryLaunch(generation: launchGen, attempt: attempt)
            ]

        case (.attempting(_, let attempt, let maxAttempts, let interval), .retryableFailureOccurred):
            if attempt >= maxAttempts {
                state = .exhausted(attempts: attempt)
                return [.cancelCountdownTimer]
            }
            let nextAttempt = attempt + 1
            let gen = allocateGeneration()
            state = .waiting(
                generation: gen,
                attempt: nextAttempt,
                maxAttempts: maxAttempts,
                intervalSeconds: interval,
                remainingSeconds: interval
            )
            return [.cancelCountdownTimer, .startCountdownTimer(generation: gen)]

        case (.waiting, .nonRetryableOutcomeOrAllocated),
             (.attempting, .nonRetryableOutcomeOrAllocated),
             (.exhausted, .nonRetryableOutcomeOrAllocated):
            state = .idle
            return [.cancelCountdownTimer]

        case (.waiting, .cancel),
             (.attempting, .cancel),
             (.exhausted, .cancel):
            state = .idle
            return [.cancelCountdownTimer]

        case (.idle, .tick),
             (.idle, .triggerNow),
             (.idle, .retryableFailureOccurred),
             (.idle, .nonRetryableOutcomeOrAllocated),
             (.idle, .cancel),
             (.idle, .updateInterval),
             (.waiting, .retryableFailureOccurred),
             (.attempting, .tick),
             (.attempting, .triggerNow),
             (.exhausted, .tick),
             (.exhausted, .triggerNow),
             (.exhausted, .retryableFailureOccurred),
             (.exhausted, .updateInterval):
            return []
        }
    }
}

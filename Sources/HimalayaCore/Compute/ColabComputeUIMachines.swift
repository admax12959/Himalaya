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

/// Fail-closed sequential diagnostic check machine for the 7 Configuration Center items.
///
/// Key invariants:
/// 1. **Fail-closed initialization**: Required items start `.unchecked` (never `.passed`); optional
///    `.cfToken` starts `.optionalUnset` when not configured.
/// 2. **Anti-vacuous green**: `.allReady` is returned ONLY when EVERY applicable item is `.passed`
///    and ZERO items are `.unchecked`, `.checking`, or `.failed`. `.optionalUnset` never triggers false green.
/// 3. **Bounded 10s liveness**: Each in-flight item carries a `10s` timeout (`perItemTimeoutSeconds = 10`)
///    that transitions `.checking` -> `.failed(.timeout)` and advances to the next queued item.
/// 4. **Monotonic `probeGeneration`**: Stale completion/timeout callbacks from superseded or invalidated
///    runs are dropped as no-ops (`[]`).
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
    public private(set) var activeItem: ComputeCheckItemID?
    public private(set) var pendingQueue: [ComputeCheckItemID]

    public init(hasCloudflareToken: Bool = false) {
        self.statuses = Self.initialStatuses(hasCloudflareToken: hasCloudflareToken)
        self.probeGeneration = 0
        self.activeItem = nil
        self.pendingQueue = []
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
        activeItem != nil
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

    @discardableResult
    public mutating func transition(_ event: Event) -> [Effect] {
        switch event {
        case .startCheckAll(let hasCloudflareToken):
            guard !isChecking else { return [] }
            let gen = bumpGeneration()
            statuses = Self.initialStatuses(hasCloudflareToken: hasCloudflareToken)
            let queue = ComputeCheckItemID.allCases.filter { status(for: $0) != .optionalUnset }
            guard let first = queue.first else {
                return []
            }
            activeItem = first
            pendingQueue = Array(queue.dropFirst())
            statuses[first] = .checking
            return [.runCheckItem(generation: gen, item: first, timeoutSeconds: Self.perItemTimeoutSeconds)]

        case .itemCompleted(let gen, let item, let reportedStatus):
            guard gen == probeGeneration, activeItem == item else {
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
            return advanceQueue(generation: gen)

        case .itemTimedOut(let gen, let item):
            guard gen == probeGeneration, activeItem == item else {
                return []
            }
            statuses[item] = .failed(.timeout)
            return advanceQueue(generation: gen)

        case .invalidate(let item, let hasCloudflareToken):
            let resetStatus: ComputeCheckStatus = (item == .cfToken && !hasCloudflareToken) ? .optionalUnset : .unchecked
            statuses[item] = resetStatus
            if activeItem == item {
                let gen = bumpGeneration()
                return advanceQueue(generation: gen)
            }
            if item == .cfToken && !hasCloudflareToken {
                pendingQueue.removeAll { $0 == .cfToken }
            }
            return []

        case .cancelCheckAll:
            guard isChecking else { return [] }
            _ = bumpGeneration()
            if let current = activeItem, statuses[current] == .checking {
                statuses[current] = .unchecked
            }
            activeItem = nil
            pendingQueue = []
            return [.cancelAllCheckTasks]

        case .reset(let hasCloudflareToken):
            let wasChecking = isChecking
            _ = bumpGeneration()
            statuses = Self.initialStatuses(hasCloudflareToken: hasCloudflareToken)
            activeItem = nil
            pendingQueue = []
            return wasChecking ? [.cancelAllCheckTasks] : []
        }
    }

    private mutating func advanceQueue(generation: UInt64) -> [Effect] {
        while !pendingQueue.isEmpty {
            let next = pendingQueue.removeFirst()
            if status(for: next) == .optionalUnset {
                continue
            }
            activeItem = next
            statuses[next] = .checking
            return [.runCheckItem(generation: generation, item: next, timeoutSeconds: Self.perItemTimeoutSeconds)]
        }
        activeItem = nil
        return []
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
public enum OrphanBulkStopState: Sendable, Equatable, Hashable {
    case idle
    case confirming(generation: UInt64)

    public var isConfirming: Bool {
        if case .confirming = self { return true }
        return false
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

        case armStop(endpoint: String)
        case confirmStopExpired(endpoint: String, generation: UInt64)
        case cancelStopConfirm(endpoint: String)
        case confirmStop(endpoint: String)
        case retryStop(endpoint: String)
        case stopVerified(endpoint: String)
        case stopUnverified(endpoint: String)
        case removeStoppedRow(endpoint: String)

        case armStopAll
        case bulkStopExpired(generation: UInt64)
        case confirmStopAll

        case requestAttach(endpoint: String, pipelineBusy: Bool)
        case attachSucceeded(endpoint: String)
        case attachCancelledOrFailed(endpoint: String)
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

    public init(
        bannerPhase: OrphanBannerPhase = .hidden,
        endpoints: [String] = [],
        rowPhases: [String: OrphanRowPhase] = [:],
        bulkStop: OrphanBulkStopState = .idle,
        nextGeneration: UInt64 = 1
    ) {
        self.bannerPhase = bannerPhase
        self.endpoints = endpoints
        self.rowPhases = rowPhases
        self.bulkStop = bulkStop
        self.nextGeneration = nextGeneration == 0 ? 1 : nextGeneration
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

    private mutating func allocateGeneration() -> UInt64 {
        let current = nextGeneration == 0 ? 1 : nextGeneration
        var next = current &+ 1
        if next == 0 { next = 1 }
        nextGeneration = next
        return current
    }

    @discardableResult
    public mutating func transition(_ event: Event) -> [Effect] {
        switch event {
        case .accountSignedOut:
            bannerPhase = .hidden
            endpoints = []
            rowPhases = [:]
            bulkStop = .idle
            return []

        case .scanFailed:
            bannerPhase = .scanFailed
            bulkStop = .idle
            return []

        case .sessionsRefreshed(let incoming):
            // Deduplicate preserving order
            var unique: [String] = []
            var seen = Set<String>()
            for ep in incoming where !ep.isEmpty && !seen.contains(ep) {
                seen.insert(ep)
                unique.append(ep)
            }
            var nextRows: [String: OrphanRowPhase] = [:]
            for ep in unique {
                nextRows[ep] = rowPhases[ep] ?? .idle
            }
            endpoints = unique
            rowPhases = nextRows
            if unique.count < 2 || isAnyRowAttaching {
                bulkStop = .idle
            }
            if unique.isEmpty {
                if bannerPhase == .collapsed || bannerPhase == .expanded {
                    bannerPhase = .settled
                    return [.scheduleSettledDismiss(delayMs: Self.settledBannerHoldMs)]
                } else if bannerPhase == .scanFailed {
                    bannerPhase = .hidden
                }
            } else {
                if bannerPhase == .hidden || bannerPhase == .settled || bannerPhase == .scanFailed {
                    bannerPhase = .collapsed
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
            }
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
            rowPhases[endpoint] = .verifyingStop
            if eligibleForBulkStopCount < 2 {
                bulkStop = .idle
            }
            return [.stopExternalSession(endpoint: endpoint)]

        case .retryStop(let endpoint):
            guard !isAnyRowAttaching, rowPhases[endpoint] == .unverifiedStop else {
                return []
            }
            rowPhases[endpoint] = .verifyingStop
            return [.stopExternalSession(endpoint: endpoint)]

        case .stopVerified(let endpoint):
            guard rowPhases[endpoint] == .verifyingStop else {
                return []
            }
            rowPhases[endpoint] = .stopped
            return []

        case .stopUnverified(let endpoint):
            guard rowPhases[endpoint] == .verifyingStop else {
                return []
            }
            rowPhases[endpoint] = .unverifiedStop
            return []

        case .removeStoppedRow(let endpoint):
            guard rowPhases[endpoint] == .stopped else {
                return []
            }
            endpoints.removeAll { $0 == endpoint }
            rowPhases.removeValue(forKey: endpoint)
            if eligibleForBulkStopCount < 2 {
                bulkStop = .idle
            }
            if endpoints.isEmpty && bannerPhase != .hidden && bannerPhase != .scanFailed {
                bannerPhase = .settled
                return [.scheduleSettledDismiss(delayMs: Self.settledBannerHoldMs)]
            }
            return []

        // MARK: Bulk Stop Flow (locked when ANY row is attaching)
        case .armStopAll:
            guard !isAnyRowAttaching, endpoints.count > 1, eligibleForBulkStopCount > 1 else {
                return []
            }
            let gen = allocateGeneration()
            bulkStop = .confirming(generation: gen)
            return [.scheduleBulkConfirmExpiry(generation: gen, delayMs: Self.confirmCoyoteMs)]

        case .bulkStopExpired(let gen):
            guard case .confirming(let activeGen) = bulkStop, activeGen == gen else {
                return []
            }
            bulkStop = .idle
            return []

        case .confirmStopAll:
            guard !isAnyRowAttaching, case .confirming = bulkStop else {
                return []
            }
            bulkStop = .idle
            var effects: [Effect] = []
            for ep in endpoints {
                if let phase = rowPhases[ep], phase == .idle || phase.isConfirmingStop {
                    rowPhases[ep] = .verifyingStop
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
            rowPhases[endpoint] = .attaching
            effects.append(.startPipelineExternalTakeover(endpoint: endpoint))
            return effects

        case .attachSucceeded(let endpoint):
            guard rowPhases[endpoint] == .attaching else {
                return []
            }
            endpoints.removeAll { $0 == endpoint }
            rowPhases.removeValue(forKey: endpoint)
            if endpoints.isEmpty && bannerPhase != .hidden && bannerPhase != .scanFailed {
                bannerPhase = .settled
                return [.scheduleSettledDismiss(delayMs: Self.settledBannerHoldMs)]
            }
            return []

        case .attachCancelledOrFailed(let endpoint):
            guard rowPhases[endpoint] == .attaching else {
                return []
            }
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
            } else if rowPhases[endpoint] == .attaching {
                rowPhases[endpoint] = .idle
            }
            if bannerPhase != .scanFailed {
                bannerPhase = .expanded
            }
            return []
        }
    }

    private var eligibleForBulkStopCount: Int {
        endpoints.filter { ep in
            guard let phase = rowPhases[ep] else { return false }
            return phase == .idle || phase.isConfirmingStop
        }.count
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

/// Explicit 150ms spinner reveal gate (prevents sub-150ms flash and never stacks double delays).
public enum ComputeSpinnerGatePhase: Sendable, Equatable, Hashable {
    case hidden
    case delaying(generation: UInt64)
    case visible

    public var isSpinnerVisible: Bool {
        self == .visible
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
/// - Spinner reveal delay gate: `150ms`
/// - Content width breakpoint hysteresis: `600pt ±7pt` (`< 593pt` compact, `>= 607pt` regular)
/// - Recent-run load highlight hitstop: `220ms`
/// - Shutdown receipt hold hitstop: `2000ms`
/// - Copy-address confirmation hitstop: `1200ms`
public struct ComputeStageUXMachine: Sendable, Equatable, Hashable {
    public static let popoverCoyoteMs: Int = 180
    public static let balanceHoverDelayMs: Int = 350
    public static let balanceLeaveCoyoteMs: Int = 180
    public static let spinnerRevealDelayMs: Int = 150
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

        // 150ms spinner delay gate
        case asyncWorkStarted
        case spinnerGateExpired(generation: UInt64)
        case asyncWorkFinished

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
        case scheduleSpinnerReveal(generation: UInt64, delayMs: Int)
        case cancelSpinnerTimer
        case scheduleHitstopExpiry(generation: UInt64, delayMs: Int)
        case cancelHitstopTimer
    }

    public private(set) var isCompactLayout: Bool
    public private(set) var popoverPhase: ComputePopoverPhase
    public private(set) var balanceHoverPhase: ComputeBalanceHoverPhase
    public private(set) var spinnerGatePhase: ComputeSpinnerGatePhase
    public private(set) var hitstopPhase: ComputeHitstopPhase
    public private(set) var nextGeneration: UInt64

    public init(
        isCompactLayout: Bool = false,
        popoverPhase: ComputePopoverPhase = .closed,
        balanceHoverPhase: ComputeBalanceHoverPhase = .hidden,
        spinnerGatePhase: ComputeSpinnerGatePhase = .hidden,
        hitstopPhase: ComputeHitstopPhase = .none,
        nextGeneration: UInt64 = 1
    ) {
        self.isCompactLayout = isCompactLayout
        self.popoverPhase = popoverPhase
        self.balanceHoverPhase = balanceHoverPhase
        self.spinnerGatePhase = spinnerGatePhase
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

    @discardableResult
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

        // MARK: Balance Hovercard (350ms open, 180ms leave)
        case .balancePointerEntered:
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

        // MARK: 150ms Spinner Reveal Gate
        case .asyncWorkStarted:
            // Never stack double delays if already delaying or visible.
            guard spinnerGatePhase == .hidden else { return [] }
            let gen = allocateGeneration()
            spinnerGatePhase = .delaying(generation: gen)
            return [.scheduleSpinnerReveal(generation: gen, delayMs: Self.spinnerRevealDelayMs)]

        case .spinnerGateExpired(let gen):
            guard case .delaying(let activeGen) = spinnerGatePhase, activeGen == gen else {
                return []
            }
            spinnerGatePhase = .visible
            return []

        case .asyncWorkFinished:
            guard spinnerGatePhase != .hidden else { return [] }
            spinnerGatePhase = .hidden
            return [.cancelSpinnerTimer]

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
            if spinnerGatePhase != .hidden {
                spinnerGatePhase = .hidden
                effects.append(.cancelSpinnerTimer)
            }
            if hitstopPhase != .none {
                hitstopPhase = .none
                effects.append(.cancelHitstopTimer)
            }
            return effects
        }
    }
}

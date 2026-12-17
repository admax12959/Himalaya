public import Foundation

internal func allocateNonZeroGeneration(_ nextCounter: inout UInt64) -> UInt64 {
    let current = nextCounter == 0 ? 1 : nextCounter
    let next = current &+ 1
    nextCounter = next == 0 ? 1 : next
    return current
}

internal func nextNonZeroAfter(_ active: UInt64, minimum nextCounter: UInt64) -> UInt64 {
    let base = nextCounter == 0 ? 1 : nextCounter
    guard active > 0 else { return base }
    let minNext = active &+ 1 == 0 ? 1 : active &+ 1
    return max(base, minNext)
}

internal func trimWhitespace(_ raw: String) -> String {
    var sub = raw[...]
    while let first = sub.first, first.isWhitespace { sub = sub.dropFirst() }
    while let last = sub.last, last.isWhitespace { sub = sub.dropLast() }
    return String(sub)
}

// MARK: - 1. ComputePreflightCheckMachine

public enum ComputePreflightReadinessSummary: Sendable, Equatable, Hashable {
    case checking(completedCount: Int, totalCount: Int)
    case hasProblems(problemItems: [ComputeCheckItemID])
    case incompleteUnchecked(uncheckedCount: Int)
    case allReady

    public var isAllReady: Bool { self == .allReady }
}

/// Fail-closed parallel fan-out diagnostic check machine for the 6 Configuration Center items.
public struct ComputePreflightCheckMachine: Sendable, Equatable, Hashable {
    public static let perItemTimeoutSeconds: Int = 10

    public enum Event: Sendable, Equatable, Hashable {
        case startCheckAll
        case itemCompleted(generation: UInt64, item: ComputeCheckItemID, status: ComputeCheckStatus)
        case itemTimedOut(generation: UInt64, item: ComputeCheckItemID)
        case invalidate(item: ComputeCheckItemID)
        case cancelCheckAll
        case reset
    }

    public enum Effect: Sendable, Equatable, Hashable {
        case runCheckItem(generation: UInt64, item: ComputeCheckItemID, timeoutSeconds: Int)
        case cancelAllCheckTasks
    }

    public private(set) var statuses: [ComputeCheckItemID: ComputeCheckStatus]
    public private(set) var probeGeneration: UInt64
    public private(set) var inFlightItems: Set<ComputeCheckItemID>

    public var activeItem: ComputeCheckItemID? { ComputeCheckItemID.allCases.first { inFlightItems.contains($0) } }
    public var pendingQueue: [ComputeCheckItemID] { [] }
    public var isChecking: Bool { !inFlightItems.isEmpty }

    public init() {
        self.statuses = Self.initialStatuses()
        self.probeGeneration = 0
        self.inFlightItems = []
    }

    public static func initialStatuses() -> [ComputeCheckItemID: ComputeCheckStatus] {
        Dictionary(uniqueKeysWithValues: ComputeCheckItemID.allCases.map { ($0, .unchecked) })
    }

    public func status(for item: ComputeCheckItemID) -> ComputeCheckStatus {
        statuses[item] ?? .unchecked
    }

    public var readinessSummary: ComputePreflightReadinessSummary {
        let allItems = ComputeCheckItemID.allCases
        if isChecking {
            let done = allItems.filter { let s = status(for: $0); return s != .unchecked && s != .checking }.count
            return .checking(completedCount: done, totalCount: allItems.count)
        }
        let problems = allItems.filter { status(for: $0).isFailed }
        if !problems.isEmpty { return .hasProblems(problemItems: problems) }
        let unchecked = allItems.filter { status(for: $0).isUnchecked }.count
        if unchecked > 0 { return .incompleteUnchecked(uncheckedCount: unchecked) }
        if !allItems.isEmpty && allItems.allSatisfy({ status(for: $0).isPassed }) { return .allReady }
        return .incompleteUnchecked(uncheckedCount: allItems.count)
    }

    private mutating func bumpGeneration() -> UInt64 {
        let next = probeGeneration &+ 1
        probeGeneration = next == 0 ? 1 : next
        return probeGeneration
    }

    public mutating func transition(_ event: Event) -> [Effect] {
        switch event {
        case .startCheckAll:
            guard !isChecking else { return [] }
            let gen = bumpGeneration()
            let items = ComputeCheckItemID.allCases
            statuses = Dictionary(uniqueKeysWithValues: items.map { ($0, .checking) })
            inFlightItems = Set(items)
            return items.map { .runCheckItem(generation: gen, item: $0, timeoutSeconds: Self.perItemTimeoutSeconds) }

        case .itemCompleted(let gen, let item, let reported):
            guard gen == probeGeneration, inFlightItems.contains(item) else { return [] }
            statuses[item] = switch reported {
            case .passed: .passed
            case .failed(let kind): .failed(kind)
            case .unchecked, .checking: .failed(.unavailable)
            }
            inFlightItems.remove(item)
            return []

        case .itemTimedOut(let gen, let item):
            guard gen == probeGeneration, inFlightItems.contains(item) else { return [] }
            statuses[item] = .failed(.timeout)
            inFlightItems.remove(item)
            return []

        case .invalidate(let item):
            statuses[item] = .unchecked
            if inFlightItems.remove(item) != nil, inFlightItems.isEmpty {
                _ = bumpGeneration()
                return [.cancelAllCheckTasks]
            }
            return []

        case .cancelCheckAll:
            guard isChecking else { return [] }
            _ = bumpGeneration()
            for item in inFlightItems where statuses[item] == .checking { statuses[item] = .unchecked }
            inFlightItems = []
            return [.cancelAllCheckTasks]

        case .reset:
            let wasChecking = isChecking
            _ = bumpGeneration()
            statuses = Self.initialStatuses()
            inFlightItems = []
            return wasChecking ? [.cancelAllCheckTasks] : []
        }
    }
}

// MARK: - 2. OrphanInstancesBannerMachine

public enum OrphanBannerPhase: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case hidden, collapsed, expanded, settled, scanFailed
}

public enum OrphanRowPhase: Sendable, Equatable, Hashable {
    case idle, confirmingStop(generation: UInt64), verifyingStop, stopped, unverifiedStop, attaching

    public var isConfirmingStop: Bool { if case .confirmingStop = self { true } else { false } }
    public var isAttaching: Bool { self == .attaching }
}

public enum OrphanBulkStopState: Sendable, Equatable, Hashable {
    case idle
    case confirming(generation: UInt64, targetEndpoints: Set<String> = [])

    public var isConfirming: Bool { if case .confirming = self { true } else { false } }
    public var targetEndpoints: Set<String> { if case .confirming(_, let t) = self { t } else { [] } }
}

/// Explicit `Sendable` FSM governing the external-billing banner and its per-instance actions (CE #1 hardened).
public struct OrphanInstancesBannerMachine: Sendable, Equatable, Hashable {
    public static let confirmCoyoteMs: Int = 3_000
    public static let settledBannerHoldMs: Int = 1_200

    public enum Event: Sendable, Equatable, Hashable {
        case sessionsRefreshed(endpoints: [String]), scanFailed, toggleExpanded, settledHoldExpired
        case settledHoldExpiredForGeneration(generation: UInt64)
        case armStop(endpoint: String), confirmStopExpired(endpoint: String, generation: UInt64)
        case cancelStopConfirm(endpoint: String), confirmStop(endpoint: String), retryStop(endpoint: String)
        case stopVerified(endpoint: String, generation: UInt64? = nil)
        case stopUnverified(endpoint: String, generation: UInt64? = nil)
        case removeStoppedRow(endpoint: String, generation: UInt64? = nil)
        case armStopAll, bulkStopExpired(generation: UInt64), confirmStopAll
        case requestAttach(endpoint: String, pipelineBusy: Bool)
        case attachSucceeded(endpoint: String, generation: UInt64? = nil)
        case attachCancelledOrFailed(endpoint: String, generation: UInt64? = nil)
        case surfaceDetachedSession(endpoint: String), accountSignedOut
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
        self.attachGeneration = rowPhases.values.contains(where: \.isAttaching) ? attachGeneration : 0
        self.settledGeneration = bannerPhase == .settled ? settledGeneration : 0
    }

    public var isAnyRowAttaching: Bool { rowPhases.values.contains(where: \.isAttaching) }
    public var attachingEndpoint: String? { endpoints.first { rowPhases[$0] == .attaching } }
    public func rowPhase(for endpoint: String) -> OrphanRowPhase? { rowPhases[endpoint] }
    public func activeStopGeneration(for endpoint: String) -> UInt64? { stopGenerations[endpoint] }

    private var eligibleForBulkStopEndpoints: [String] {
        endpoints.filter { rowPhases[$0].map { $0 == .idle || $0.isConfirmingStop } ?? false }
    }

    private mutating func enterSettledBanner() -> [Effect] {
        bannerPhase = .settled
        settledGeneration = allocateNonZeroGeneration(&nextGeneration)
        return [.scheduleSettledDismiss(delayMs: Self.settledBannerHoldMs)]
    }

    private func matchesStopGen(_ gen: UInt64?, for endpoint: String) -> Bool {
        gen == nil || stopGenerations[endpoint] == gen
    }

    private func matchesAttachGen(_ gen: UInt64?) -> Bool {
        gen == nil || (attachGeneration != 0 && gen == attachGeneration)
    }

    private mutating func startVerifyingStop(_ endpoint: String) -> [Effect] {
        stopGenerations[endpoint] = allocateNonZeroGeneration(&nextGeneration)
        rowPhases[endpoint] = .verifyingStop
        if eligibleForBulkStopEndpoints.count < 2 { bulkStop = .idle }
        return [.stopExternalSession(endpoint: endpoint)]
    }

    public mutating func transition(_ event: Event) -> [Effect] {
        switch event {
        case .accountSignedOut:
            bannerPhase = .hidden; endpoints = []; rowPhases = [:]; bulkStop = .idle
            stopGenerations = [:]; attachGeneration = 0; settledGeneration = 0
            return []

        case .scanFailed:
            bannerPhase = .scanFailed; bulkStop = .idle; settledGeneration = 0
            return []

        case .sessionsRefreshed(let incoming):
            let previous = endpoints
            var unique: [String] = []
            var seen = Set<String>()
            for ep in incoming where !ep.isEmpty && seen.insert(ep).inserted { unique.append(ep) }
            // CE #1: preserve actively `.attaching` endpoints across intermediate refreshes.
            for ep in previous where rowPhases[ep] == .attaching && seen.insert(ep).inserted { unique.append(ep) }
            var nextRows: [String: OrphanRowPhase] = [:]
            var nextStopGens: [String: UInt64] = [:]
            for ep in unique {
                let phase = rowPhases[ep] ?? .idle
                nextRows[ep] = phase
                if (phase == .verifyingStop || phase == .stopped), let g = stopGenerations[ep] { nextStopGens[ep] = g }
            }
            endpoints = unique; rowPhases = nextRows; stopGenerations = nextStopGens
            if !isAnyRowAttaching { attachGeneration = 0 }
            if unique != previous || eligibleForBulkStopEndpoints.count < 2 || isAnyRowAttaching { bulkStop = .idle }
            if unique.isEmpty {
                if bannerPhase == .collapsed || bannerPhase == .expanded { return enterSettledBanner() }
                if bannerPhase == .scanFailed { bannerPhase = .hidden; settledGeneration = 0 }
            } else if bannerPhase == .hidden || bannerPhase == .settled || bannerPhase == .scanFailed {
                bannerPhase = .collapsed; settledGeneration = 0
            }
            return []

        case .toggleExpanded:
            if bannerPhase == .collapsed { bannerPhase = .expanded }
            else if bannerPhase == .expanded { bannerPhase = .collapsed }
            return []

        case .settledHoldExpired:
            if bannerPhase == .settled { bannerPhase = .hidden; settledGeneration = 0 }
            return []

        case .settledHoldExpiredForGeneration(let gen):
            guard bannerPhase == .settled, settledGeneration != 0, gen == settledGeneration else { return [] }
            bannerPhase = .hidden; settledGeneration = 0
            return []

        case .armStop(let ep):
            guard !isAnyRowAttaching, rowPhases[ep] == .idle else { return [] }
            let gen = allocateNonZeroGeneration(&nextGeneration)
            rowPhases[ep] = .confirmingStop(generation: gen)
            return [.scheduleRowConfirmExpiry(endpoint: ep, generation: gen, delayMs: Self.confirmCoyoteMs)]

        case .confirmStopExpired(let ep, let gen):
            if case .confirmingStop(let activeGen) = rowPhases[ep], activeGen == gen { rowPhases[ep] = .idle }
            return []

        case .cancelStopConfirm(let ep):
            if case .confirmingStop = rowPhases[ep] { rowPhases[ep] = .idle }
            return []

        case .confirmStop(let ep):
            guard !isAnyRowAttaching, case .confirmingStop = rowPhases[ep] else { return [] }
            return startVerifyingStop(ep)

        case .retryStop(let ep):
            guard !isAnyRowAttaching, rowPhases[ep] == .unverifiedStop else { return [] }
            return startVerifyingStop(ep)

        case .stopVerified(let ep, let gen):
            guard rowPhases[ep] == .verifyingStop, matchesStopGen(gen, for: ep) else { return [] }
            rowPhases[ep] = .stopped
            return []

        case .stopUnverified(let ep, let gen):
            guard rowPhases[ep] == .verifyingStop, matchesStopGen(gen, for: ep) else { return [] }
            rowPhases[ep] = .unverifiedStop; stopGenerations.removeValue(forKey: ep)
            return []

        case .removeStoppedRow(let ep, let gen):
            guard rowPhases[ep] == .stopped, matchesStopGen(gen, for: ep) else { return [] }
            endpoints.removeAll { $0 == ep }; rowPhases.removeValue(forKey: ep); stopGenerations.removeValue(forKey: ep)
            if eligibleForBulkStopEndpoints.count < 2 { bulkStop = .idle }
            return (endpoints.isEmpty && bannerPhase != .hidden && bannerPhase != .scanFailed) ? enterSettledBanner() : []

        case .armStopAll:
            let targets = Set(eligibleForBulkStopEndpoints)
            guard !isAnyRowAttaching, endpoints.count > 1, targets.count > 1 else { return [] }
            let gen = allocateNonZeroGeneration(&nextGeneration)
            bulkStop = .confirming(generation: gen, targetEndpoints: targets)
            return [.scheduleBulkConfirmExpiry(generation: gen, delayMs: Self.confirmCoyoteMs)]

        case .bulkStopExpired(let gen):
            if case .confirming(let activeGen, _) = bulkStop, activeGen == gen { bulkStop = .idle }
            return []

        case .confirmStopAll:
            guard !isAnyRowAttaching, case .confirming(_, let snapshot) = bulkStop else { return [] }
            bulkStop = .idle
            let allowed = snapshot.isEmpty ? Set(endpoints) : snapshot
            return endpoints.flatMap { ep -> [Effect] in
                guard allowed.contains(ep), let p = rowPhases[ep], p == .idle || p.isConfirmingStop else { return [] }
                stopGenerations[ep] = allocateNonZeroGeneration(&nextGeneration)
                rowPhases[ep] = .verifyingStop
                return [.stopExternalSession(endpoint: ep)]
            }

        case .requestAttach(let ep, let pipelineBusy):
            guard !pipelineBusy, !isAnyRowAttaching, let phase = rowPhases[ep] else { return [] }
            var effects: [Effect] = []
            switch phase {
            case .idle: break
            case .confirmingStop:
                rowPhases[ep] = .idle
                effects.append(.cancelRowConfirmExpiry(endpoint: ep))
            case .verifyingStop, .stopped, .unverifiedStop, .attaching:
                return []
            }
            bulkStop = .idle
            for other in endpoints where other != ep && rowPhases[other]?.isConfirmingStop == true {
                rowPhases[other] = .idle
                effects.append(.cancelRowConfirmExpiry(endpoint: other))
            }
            attachGeneration = allocateNonZeroGeneration(&nextGeneration)
            rowPhases[ep] = .attaching
            effects.append(.startPipelineExternalTakeover(endpoint: ep))
            return effects

        case .attachSucceeded(let ep, let gen):
            guard rowPhases[ep] == .attaching, matchesAttachGen(gen) else { return [] }
            attachGeneration = 0
            endpoints.removeAll { $0 == ep }; rowPhases.removeValue(forKey: ep); stopGenerations.removeValue(forKey: ep)
            return (endpoints.isEmpty && bannerPhase != .hidden && bannerPhase != .scanFailed) ? enterSettledBanner() : []

        case .attachCancelledOrFailed(let ep, let gen):
            guard rowPhases[ep] == .attaching, matchesAttachGen(gen) else { return [] }
            attachGeneration = 0
            if !endpoints.contains(ep) { endpoints.append(ep); bulkStop = .idle }
            rowPhases[ep] = .idle
            if bannerPhase != .scanFailed { bannerPhase = .expanded; settledGeneration = 0 }
            return []

        case .surfaceDetachedSession(let ep):
            guard !ep.isEmpty else { return [] }
            if rowPhases[ep] == nil {
                endpoints.append(ep); rowPhases[ep] = .idle; bulkStop = .idle
            } else if rowPhases[ep] == .attaching {
                attachGeneration = 0; rowPhases[ep] = .idle
            }
            if bannerPhase != .scanFailed { bannerPhase = .expanded; settledGeneration = 0 }
            return []
        }
    }
}

// MARK: - 3. ComputeStageUXMachine

public enum ComputeWidthZone: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case below593, hysteresisBand, above607
    public static let compactEnterThresholdPt: Double = 593.0
    public static let compactExitThresholdPt: Double = 607.0

    public static func classify(_ contentWidth: Double) -> ComputeWidthZone {
        contentWidth < compactEnterThresholdPt ? .below593 : (contentWidth >= compactExitThresholdPt ? .above607 : .hysteresisBand)
    }
}

public enum ComputePopoverToken: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case gpu, model, hotSwapModel, drive, port, cloudflare
    case idleTimeout, shutdownAction, connectionHealth, codingAgents, sniperSchedule, account
}

public enum ComputePopoverPhase: Sendable, Equatable, Hashable {
    case closed, open(token: ComputePopoverToken), lingering(token: ComputePopoverToken, generation: UInt64)

    public var activeToken: ComputePopoverToken? {
        switch self { case .closed: nil; case .open(let t), .lingering(let t, _): t }
    }
    public var isVisible: Bool { activeToken != nil }
}

public enum ComputeBalanceHoverPhase: Sendable, Equatable, Hashable {
    case hidden, pendingOpen(generation: UInt64), visible, lingering(generation: UInt64)
    public var isVisible: Bool { switch self { case .visible, .lingering: true; case .hidden, .pendingOpen: false } }
}

public enum ComputeHitstopPhase: Sendable, Equatable, Hashable {
    case none, presetLoadedFlash(generation: UInt64), receiptHold(generation: UInt64), copiedConfirmation(generation: UInt64)

    public var isPresetFlashActive: Bool { if case .presetLoadedFlash = self { true } else { false } }
    public var isReceiptHoldActive: Bool { if case .receiptHold = self { true } else { false } }
    public var isCopyConfirmed: Bool { if case .copiedConfirmation = self { true } else { false } }
}

/// Unified pure interaction-feel FSM for the Compute stage surface.
public struct ComputeStageUXMachine: Sendable, Equatable, Hashable {
    public static let popoverCoyoteMs: Int = 180
    public static let balanceHoverDelayMs: Int = 350
    public static let balanceLeaveCoyoteMs: Int = 180
    public static let loadPresetFlashHitstopMs: Int = 220
    public static let receiptHitstopMs: Int = 2_000
    public static let copyConfirmHitstopMs: Int = 1_200
    public static let portInputDebounceMs: Int = 300

    public enum Event: Sendable, Equatable, Hashable {
        case widthZoneChanged(ComputeWidthZone)
        case openPopover(ComputePopoverToken), pointerEnteredPopoverOrAnchor(ComputePopoverToken)
        case pointerLeftPopoverAndAnchor, popoverLingerExpired(generation: UInt64), closePopover
        case balancePointerEntered, balanceHoverDelayExpired(generation: UInt64), balancePointerLeft
        case balanceLeaveLingerExpired(generation: UInt64), dismissBalanceHover
        case triggerPresetLoadedFlash, triggerReceiptHold, triggerCopiedConfirmation
        case hitstopExpired(generation: UInt64), clearHitstop, disappear
    }

    public enum Effect: Sendable, Equatable, Hashable {
        case schedulePopoverClose(generation: UInt64, delayMs: Int), cancelPopoverTimer
        case scheduleBalanceHoverOpen(generation: UInt64, delayMs: Int)
        case scheduleBalanceHoverClose(generation: UInt64, delayMs: Int), cancelBalanceHoverTimer
        case scheduleHitstopExpiry(generation: UInt64, delayMs: Int), cancelHitstopTimer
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
        self.isCompactLayout = isCompactLayout; self.popoverPhase = popoverPhase
        self.balanceHoverPhase = balanceHoverPhase; self.hitstopPhase = hitstopPhase
        self.nextGeneration = nextGeneration == 0 ? 1 : nextGeneration
    }

    private mutating func startHitstop(_ makePhase: (UInt64) -> ComputeHitstopPhase, delayMs: Int) -> [Effect] {
        let gen = allocateNonZeroGeneration(&nextGeneration)
        hitstopPhase = makePhase(gen)
        return [.cancelHitstopTimer, .scheduleHitstopExpiry(generation: gen, delayMs: delayMs)]
    }

    public mutating func transition(_ event: Event) -> [Effect] {
        switch event {
        case .widthZoneChanged(let zone):
            if zone == .below593 { isCompactLayout = true } else if zone == .above607 { isCompactLayout = false }
            return []

        case .openPopover(let token):
            var effects: [Effect] = [.cancelPopoverTimer]
            if balanceHoverPhase != .hidden { balanceHoverPhase = .hidden; effects.append(.cancelBalanceHoverTimer) }
            popoverPhase = popoverPhase.activeToken == token ? .closed : .open(token: token)
            return effects

        case .pointerEnteredPopoverOrAnchor(let token):
            guard case .lingering(let active, _) = popoverPhase, active == token else { return [] }
            popoverPhase = .open(token: token)
            return [.cancelPopoverTimer]

        case .pointerLeftPopoverAndAnchor:
            guard case .open(let token) = popoverPhase else { return [] }
            let gen = allocateNonZeroGeneration(&nextGeneration)
            popoverPhase = .lingering(token: token, generation: gen)
            return [.schedulePopoverClose(generation: gen, delayMs: Self.popoverCoyoteMs)]

        case .popoverLingerExpired(let gen):
            if case .lingering(_, let activeGen) = popoverPhase, activeGen == gen { popoverPhase = .closed }
            return []

        case .closePopover:
            guard popoverPhase != .closed else { return [] }
            popoverPhase = .closed
            return [.cancelPopoverTimer]

        case .balancePointerEntered:
            guard !popoverPhase.isVisible else { return [] }
            switch balanceHoverPhase {
            case .hidden:
                let gen = allocateNonZeroGeneration(&nextGeneration)
                balanceHoverPhase = .pendingOpen(generation: gen)
                return [.scheduleBalanceHoverOpen(generation: gen, delayMs: Self.balanceHoverDelayMs)]
            case .lingering:
                balanceHoverPhase = .visible
                return [.cancelBalanceHoverTimer]
            case .pendingOpen, .visible: return []
            }

        case .balanceHoverDelayExpired(let gen):
            guard case .pendingOpen(let activeGen) = balanceHoverPhase, activeGen == gen else { return [] }
            if popoverPhase.isVisible { balanceHoverPhase = .hidden; return [.cancelBalanceHoverTimer] }
            balanceHoverPhase = .visible
            return []

        case .balancePointerLeft:
            switch balanceHoverPhase {
            case .pendingOpen:
                balanceHoverPhase = .hidden
                return [.cancelBalanceHoverTimer]
            case .visible:
                let gen = allocateNonZeroGeneration(&nextGeneration)
                balanceHoverPhase = .lingering(generation: gen)
                return [.scheduleBalanceHoverClose(generation: gen, delayMs: Self.balanceLeaveCoyoteMs)]
            case .hidden, .lingering: return []
            }

        case .balanceLeaveLingerExpired(let gen):
            if case .lingering(let activeGen) = balanceHoverPhase, activeGen == gen { balanceHoverPhase = .hidden }
            return []

        case .dismissBalanceHover:
            guard balanceHoverPhase != .hidden else { return [] }
            balanceHoverPhase = .hidden
            return [.cancelBalanceHoverTimer]

        case .triggerPresetLoadedFlash: return startHitstop({ .presetLoadedFlash(generation: $0) }, delayMs: Self.loadPresetFlashHitstopMs)
        case .triggerReceiptHold: return startHitstop({ .receiptHold(generation: $0) }, delayMs: Self.receiptHitstopMs)
        case .triggerCopiedConfirmation: return startHitstop({ .copiedConfirmation(generation: $0) }, delayMs: Self.copyConfirmHitstopMs)

        case .hitstopExpired(let gen):
            switch hitstopPhase {
            case .presetLoadedFlash(let g) where g == gen, .receiptHold(let g) where g == gen, .copiedConfirmation(let g) where g == gen:
                hitstopPhase = .none
            default: break
            }
            return []

        case .clearHitstop:
            guard hitstopPhase != .none else { return [] }
            hitstopPhase = .none
            return [.cancelHitstopTimer]

        case .disappear:
            var effects: [Effect] = []
            if popoverPhase != .closed { popoverPhase = .closed; effects.append(.cancelPopoverTimer) }
            if balanceHoverPhase != .hidden { balanceHoverPhase = .hidden; effects.append(.cancelBalanceHoverTimer) }
            if hitstopPhase != .none { hitstopPhase = .none; effects.append(.cancelHitstopTimer) }
            return effects
        }
    }
}

// MARK: - 4. ComputeSniperMachine

public enum SniperProbeOutcome: Sendable, Equatable, Hashable {
    case capacityMiss503, precondition412(activeAssignments: Int?), rateLimited429(retryAfterSeconds: Int?)
    case acceleratorRejected400, proxyOrBalanceTransient, hardBlocked(SniperHardBlockReason)

    public static func fromPipelineFailureReason(_ reason: ColabPipelineFailureReason) -> SniperProbeOutcome {
        switch reason {
        case .allocationCapacity503, .allocationExhausted: .capacityMiss503
        case .allocationPrecondition412(let count): .precondition412(activeAssignments: count)
        case .allocationRateLimit429(let retryAfter): .rateLimited429(retryAfterSeconds: retryAfter)
        case .allocationAcceleratorRejected400: .acceleratorRejected400
        case .allocationProxyTransient: .proxyOrBalanceTransient
        case .allocationAuthRequired: .hardBlocked(.oauthAuthorizationRequired)
        case .allocationQuotaOrDenylisted403(let denied): .hardBlocked(denied ? .denylisted403 : .quotaExceeded403)
        case .preflightRejected, .driveMountTimedOut, .bootstrapFailed, .exposeFailed, .stopUnverified:
            .hardBlocked(.launchGateBlocked)
        }
    }
}

/// Unified 5-state orthogonal FSM governing immediate continuous and scheduled time-window GPU sniping (CE #13 hardened).
public struct ComputeSniperMachine: Sendable, Equatable, Hashable {
    public static let defaultImmediateMaxAttempts: Int = 30
    public static let hardImmediateMaxAttempts: Int = 120
    public static let defaultWindowMaxAttempts: Int = 180
    public static let hardWindowMaxAttempts: Int = 360
    public static let maxConsecutive429: Int = 3
    public static let maxConsecutive412: Int = 3
    public static let maxConsecutiveThrottleOrPrecondition: Int = 4
    public static let maxConsecutiveProxyErrors: Int = 5
    public static let maxConsecutiveCapacity503: Int = 30

    /// Gentle stepped backoff for consecutive 503 capacity misses to respect Colab's ~15m G4 cooldown
    /// and avoid triggering anti-abuse high-frequency retry detectors.
    public static func capacity503BaseSeconds(baseCadence: SniperCadence, consecutive503: Int) -> Int {
        let tierFloor: Int = switch consecutive503 {
        case ..<6: baseCadence.baseSeconds
        case 6...12: 90
        case 13...20: 180
        default: 300
        }
        return max(baseCadence.baseSeconds, tierFloor)
    }

    public static func capacity503DelaySeconds(baseCadence: SniperCadence, consecutive503: Int, unitRandom: Double) -> Int {
        SniperCadence.jitteredDelaySeconds(
            baseSeconds: capacity503BaseSeconds(baseCadence: baseCadence, consecutive503: consecutive503),
            unitRandom: unitRandom
        )
    }

    public enum Mode: Sendable, Equatable, Hashable, Codable { case immediate, windowed(SniperWindowSchedule) }
    public enum BackoffReason: Sendable, Equatable, Hashable, Codable {
        case capacity503, rateLimit429(retryAfterSeconds: Int?), precondition412, acceleratorFallback400, proxyTransient
    }
    public enum StopReason: Sendable, Equatable, Hashable, Codable {
        case acquired, windowExpired(attempts: Int), exhausted(attempts: Int), hardBlocked(SniperHardBlockReason), cancelled
    }

    public enum State: Sendable, Equatable, Hashable {
        case idle
        case armed(generation: UInt64, schedule: SniperWindowSchedule, cadence: SniperCadence, candidates: [SniperCandidate], maxAttempts: Int, keepMacAwake: Bool, windowStartAt: Date, windowEndAt: Date, remainingToStartSeconds: Int)
        case waiting(generation: UInt64, mode: Mode, cadence: SniperCadence, candidates: [SniperCandidate], candidateIndex: Int, attempt: Int, maxAttempts: Int, consecutive429: Int, consecutive412: Int, consecutiveProxyErr: Int, keepMacAwake: Bool, nextProbeAt: Date, windowEndAt: Date?, remainingSeconds: Int, backoff: BackoffReason)
        case probing(generation: UInt64, mode: Mode, cadence: SniperCadence, candidates: [SniperCandidate], candidateIndex: Int, attempt: Int, maxAttempts: Int, consecutive429: Int, consecutive412: Int, consecutiveProxyErr: Int, keepMacAwake: Bool, windowEndAt: Date?, windowExpiredDuringProbe: Bool)
        case stopped(reason: StopReason)

        public var isActive: Bool { switch self { case .armed, .waiting, .probing: true; case .idle, .stopped: false } }
        public var isArmed: Bool { if case .armed = self { true } else { false } }
        public var isWaiting: Bool { if case .waiting = self { true } else { false } }
        public var isProbing: Bool { if case .probing = self { true } else { false } }

        public var activeGeneration: UInt64? {
            switch self {
            case .armed(let g, _, _, _, _, _, _, _, _), .waiting(let g, _, _, _, _, _, _, _, _, _, _, _, _, _, _), .probing(let g, _, _, _, _, _, _, _, _, _, _, _, _): g
            case .idle, .stopped: nil
            }
        }

        public var currentCandidate: SniperCandidate? {
            switch self {
            case .armed(_, _, _, let cands, _, _, _, _, _): cands.first
            case .waiting(_, _, _, let cands, let i, _, _, _, _, _, _, _, _, _, _), .probing(_, _, _, let cands, let i, _, _, _, _, _, _, _, _):
                cands.indices.contains(i) ? cands[i] : cands.first
            case .idle, .stopped: nil
            }
        }

        public var currentAttempt: Int {
            switch self {
            case .waiting(_, _, _, _, _, let a, _, _, _, _, _, _, _, _, _), .probing(_, _, _, _, _, let a, _, _, _, _, _, _, _): a
            case .stopped(.windowExpired(let a)), .stopped(.exhausted(let a)): a
            case .idle, .armed, .stopped: 0
            }
        }

        public var maxAttempts: Int {
            switch self {
            case .armed(_, _, _, _, let m, _, _, _, _), .waiting(_, _, _, _, _, _, let m, _, _, _, _, _, _, _, _), .probing(_, _, _, _, _, _, let m, _, _, _, _, _, _): m
            case .idle, .stopped: ComputeSniperMachine.defaultImmediateMaxAttempts
            }
        }

        public var remainingSeconds: Int {
            switch self {
            case .armed(_, _, _, _, _, _, _, _, let r): r
            case .waiting(_, _, _, _, _, _, _, _, _, _, _, _, _, let r, _): r
            case .idle, .probing, .stopped: 0
            }
        }
    }

    public enum Event: Sendable, Equatable, Hashable {
        case startImmediate(cadence: SniperCadence, candidates: [SniperCandidate], maxAttempts: Int = ComputeSniperMachine.defaultImmediateMaxAttempts, keepMacAwake: Bool = true, now: Date = Date(), jitterUnit: Double = 0.5, pipelineBusy: Bool = false)
        case startWindowed(schedule: SniperWindowSchedule, cadence: SniperCadence, candidates: [SniperCandidate], maxAttempts: Int = ComputeSniperMachine.defaultWindowMaxAttempts, keepMacAwake: Bool = true, pipelineBusy: Bool = false, now: Date = Date(), calendar: Calendar = .current)
        case updateCadence(SniperCadence, now: Date = Date(), jitterUnit: Double = 0.5, calendar: Calendar = .current)
        case updateKeepMacAwake(Bool)
        case reconcileClock(generation: UInt64?, now: Date, pipelineBusy: Bool = false, calendar: Calendar = .current)
        case triggerNow(now: Date = Date(), pipelineBusy: Bool = false, calendar: Calendar = .current)
        case probeSucceeded(generation: UInt64)
        case probeOutcome(generation: UInt64, outcome: SniperProbeOutcome, now: Date = Date(), jitterUnit: Double = 0.5, calendar: Calendar = .current)
        case cancel, dismissToIdle
    }

    public enum Effect: Sendable, Equatable, Hashable {
        case startTickTimer(generation: UInt64), cancelTickTimer
        case updateActivityMode(SystemActivityAssertionMode)
        case launchProbe(generation: UInt64, candidate: SniperCandidate, attempt: Int)
    }

    private struct SniperContext {
        var generation: UInt64 = 0, mode: Mode, cadence: SniperCadence, candidates: [SniperCandidate]
        var candidateIndex: Int = 0, attempt: Int = 1, maxAttempts: Int
        var consecutive429: Int = 0, consecutive412: Int = 0, consecutiveProxyErr: Int = 0
        var keepMacAwake: Bool, windowEndAt: Date?

        var safeIndex: Int { candidates.indices.contains(candidateIndex) ? candidateIndex : 0 }

        func toWaiting(nextProbeAt: Date, remainingSeconds: Int, backoff: BackoffReason) -> State {
            .waiting(generation: generation, mode: mode, cadence: cadence, candidates: candidates, candidateIndex: candidateIndex, attempt: attempt, maxAttempts: maxAttempts, consecutive429: consecutive429, consecutive412: consecutive412, consecutiveProxyErr: consecutiveProxyErr, keepMacAwake: keepMacAwake, nextProbeAt: nextProbeAt, windowEndAt: windowEndAt, remainingSeconds: remainingSeconds, backoff: backoff)
        }

        func toProbing(windowExpiredDuringProbe: Bool = false) -> State {
            .probing(generation: generation, mode: mode, cadence: cadence, candidates: candidates, candidateIndex: safeIndex, attempt: attempt, maxAttempts: maxAttempts, consecutive429: consecutive429, consecutive412: consecutive412, consecutiveProxyErr: consecutiveProxyErr, keepMacAwake: keepMacAwake, windowEndAt: windowEndAt, windowExpiredDuringProbe: windowExpiredDuringProbe)
        }
    }

    public private(set) var state: State
    public private(set) var nextGeneration: UInt64
    public private(set) var consecutiveThrottleOrPrecondition: Int
    public private(set) var consecutiveCapacity503: Int

    public init(state: State = .idle, nextGeneration: UInt64 = 1, consecutiveThrottleOrPrecondition: Int = 0, consecutiveCapacity503: Int = 0) {
        self.state = state
        self.nextGeneration = nextNonZeroAfter(state.activeGeneration ?? 0, minimum: nextGeneration)
        self.consecutiveThrottleOrPrecondition = (state.isWaiting || state.isProbing) ? max(0, consecutiveThrottleOrPrecondition) : 0
        self.consecutiveCapacity503 = (state.isWaiting || state.isProbing) ? max(0, consecutiveCapacity503) : 0
    }

    private static func activityMode(_ keepAwake: Bool) -> SystemActivityAssertionMode { keepAwake ? .preventAppNapAndIdleSleep : .preventAppNap }
    private static func positiveSecondsUntil(_ target: Date, from now: Date) -> Int { max(1, Int(ceil(target.timeIntervalSince(now)))) }

    private func waitingParts() -> (ctx: SniperContext, nextProbeAt: Date, remaining: Int, backoff: BackoffReason)? {
        guard case .waiting(let g, let m, let cad, let cands, let idx, let att, let maxA, let c429, let c412, let cProxy, let awake, let nextP, let endAt, let rem, let backoff) = state else { return nil }
        return (SniperContext(generation: g, mode: m, cadence: cad, candidates: cands, candidateIndex: idx, attempt: att, maxAttempts: maxA, consecutive429: c429, consecutive412: c412, consecutiveProxyErr: cProxy, keepMacAwake: awake, windowEndAt: endAt), nextP, rem, backoff)
    }

    private func probingParts() -> (ctx: SniperContext, expiredFlag: Bool)? {
        guard case .probing(let g, let m, let cad, let cands, let idx, let att, let maxA, let c429, let c412, let cProxy, let awake, let endAt, let exp) = state else { return nil }
        return (SniperContext(generation: g, mode: m, cadence: cad, candidates: cands, candidateIndex: idx, attempt: att, maxAttempts: maxA, consecutive429: c429, consecutive412: c412, consecutiveProxyErr: cProxy, keepMacAwake: awake, windowEndAt: endAt), exp)
    }

    private mutating func stop(_ reason: StopReason) -> [Effect] {
        consecutiveThrottleOrPrecondition = 0; consecutiveCapacity503 = 0; state = .stopped(reason: reason)
        return [.cancelTickTimer, .updateActivityMode(.none)]
    }

    private mutating func enterWaiting(_ ctx: SniperContext, delaySeconds: Int, now: Date, backoff: BackoffReason, includeActivityUpdate: Bool = false) -> [Effect] {
        var nextCtx = ctx
        let gen = allocateNonZeroGeneration(&nextGeneration)
        nextCtx.generation = gen
        let nextProbeAt = now.addingTimeInterval(TimeInterval(delaySeconds))
        let target = nextCtx.windowEndAt.map { min($0, nextProbeAt) } ?? nextProbeAt
        state = nextCtx.toWaiting(nextProbeAt: nextProbeAt, remainingSeconds: Self.positiveSecondsUntil(target, from: now), backoff: backoff)
        return includeActivityUpdate
            ? [.cancelTickTimer, .updateActivityMode(Self.activityMode(nextCtx.keepMacAwake)), .startTickTimer(generation: gen)]
            : [.cancelTickTimer, .startTickTimer(generation: gen)]
    }

    private mutating func launchProbe(_ ctx: SniperContext, includeActivityUpdate: Bool = false) -> [Effect] {
        var nextCtx = ctx
        let gen = allocateNonZeroGeneration(&nextGeneration)
        nextCtx.generation = gen
        let idx = nextCtx.safeIndex
        nextCtx.candidateIndex = idx
        state = nextCtx.toProbing(windowExpiredDuringProbe: false)
        let launch = Effect.launchProbe(generation: gen, candidate: nextCtx.candidates[idx], attempt: nextCtx.attempt)
        return includeActivityUpdate ? [.cancelTickTimer, .updateActivityMode(Self.activityMode(nextCtx.keepMacAwake)), launch] : [.cancelTickTimer, launch]
    }

    private mutating func transitionExpiredWindow(mode: Mode, cadence: SniperCadence, candidates: [SniperCandidate], attemptsCompleted: Int, maxAttempts: Int, keepMacAwake: Bool, now: Date, calendar: Calendar) -> [Effect] {
        consecutiveThrottleOrPrecondition = 0; consecutiveCapacity503 = 0
        if case .windowed(let sched) = mode, sched.recurrence == .daily,
           let next = SniperWindowMath.nextWindow(for: sched, after: now, calendar: calendar) {
            let gen = allocateNonZeroGeneration(&nextGeneration)
            state = .armed(generation: gen, schedule: sched, cadence: cadence, candidates: candidates, maxAttempts: maxAttempts, keepMacAwake: keepMacAwake, windowStartAt: next.start, windowEndAt: next.end, remainingToStartSeconds: Self.positiveSecondsUntil(next.start, from: now))
            return [.cancelTickTimer, .updateActivityMode(Self.activityMode(keepMacAwake)), .startTickTimer(generation: gen)]
        }
        return stop(.windowExpired(attempts: max(0, attemptsCompleted)))
    }

    public mutating func transition(_ event: Event) -> [Effect] {
        switch event {
        case .startImmediate(let cadence, let candidates, let rawMax, let keepAwake, let now, let jitterUnit, let pipelineBusy):
            guard !pipelineBusy else { return [] }
            guard !candidates.isEmpty else { return stop(.hardBlocked(.acceleratorQuotaUnavailable)) }
            consecutiveThrottleOrPrecondition = 0; consecutiveCapacity503 = 0
            let ctx = SniperContext(mode: .immediate, cadence: cadence, candidates: candidates, maxAttempts: max(1, min(Self.hardImmediateMaxAttempts, rawMax)), keepMacAwake: keepAwake, windowEndAt: nil)
            return enterWaiting(ctx, delaySeconds: cadence.jitteredDelaySeconds(unitRandom: jitterUnit), now: now, backoff: .capacity503, includeActivityUpdate: true)

        case .startWindowed(let sched, let cadence, let candidates, let rawMax, let keepAwake, let pipelineBusy, let now, let calendar):
            guard !pipelineBusy else { return [] }
            guard !candidates.isEmpty else { return stop(.hardBlocked(.acceleratorQuotaUnavailable)) }
            consecutiveThrottleOrPrecondition = 0; consecutiveCapacity503 = 0
            let maxAttempts = max(1, min(Self.hardWindowMaxAttempts, rawMax))
            let resolved = SniperWindowMath.resolveWindow(for: sched, at: now, calendar: calendar)
            if let active = resolved.active {
                let ctx = SniperContext(mode: .windowed(sched), cadence: cadence, candidates: candidates, maxAttempts: maxAttempts, keepMacAwake: keepAwake, windowEndAt: active.end)
                return launchProbe(ctx, includeActivityUpdate: true)
            }
            if let next = resolved.next {
                let gen = allocateNonZeroGeneration(&nextGeneration)
                state = .armed(generation: gen, schedule: sched, cadence: cadence, candidates: candidates, maxAttempts: maxAttempts, keepMacAwake: keepAwake, windowStartAt: next.start, windowEndAt: next.end, remainingToStartSeconds: Self.positiveSecondsUntil(next.start, from: now))
                return [.cancelTickTimer, .updateActivityMode(Self.activityMode(keepAwake)), .startTickTimer(generation: gen)]
            }
            return stop(.windowExpired(attempts: 0))

        case .updateCadence(let newCadence, let now, let jitterUnit, let calendar):
            if case .armed(let g, let sched, _, let cands, let maxA, let awake, let s, let e, let rem) = state {
                state = .armed(generation: g, schedule: sched, cadence: newCadence, candidates: cands, maxAttempts: maxA, keepMacAwake: awake, windowStartAt: s, windowEndAt: e, remainingToStartSeconds: rem)
                return []
            }
            if var w = waitingParts() {
                if let endAt = w.ctx.windowEndAt, now >= endAt {
                    return transitionExpiredWindow(mode: w.ctx.mode, cadence: newCadence, candidates: w.ctx.candidates, attemptsCompleted: w.ctx.attempt - 1, maxAttempts: w.ctx.maxAttempts, keepMacAwake: w.ctx.keepMacAwake, now: now, calendar: calendar)
                }
                let gen = allocateNonZeroGeneration(&nextGeneration)
                let oldCadence = w.ctx.cadence
                w.ctx.generation = gen; w.ctx.cadence = newCadence
                let (updatedNext, updatedRem): (Date, Int) = switch w.backoff {
                case .capacity503, .acceleratorFallback400:
                    {
                        let oldBase = w.backoff == .capacity503
                            ? Self.capacity503BaseSeconds(baseCadence: oldCadence, consecutive503: consecutiveCapacity503)
                            : oldCadence.baseSeconds
                        let newBase = w.backoff == .capacity503
                            ? Self.capacity503BaseSeconds(baseCadence: newCadence, consecutive503: consecutiveCapacity503)
                            : newCadence.baseSeconds
                        let delaySecs = w.backoff == .capacity503
                            ? Self.capacity503DelaySeconds(baseCadence: newCadence, consecutive503: consecutiveCapacity503, unitRandom: jitterUnit)
                            : newCadence.jitteredDelaySeconds(unitRandom: jitterUnit)
                        let candNext = now.addingTimeInterval(TimeInterval(delaySecs))
                        let nextAt = newBase > oldBase ? max(w.nextProbeAt, candNext) : min(w.nextProbeAt, candNext)
                        let target = w.ctx.windowEndAt.map { min($0, nextAt) } ?? nextAt
                        return (nextAt, Self.positiveSecondsUntil(target, from: now))
                    }()
                case .rateLimit429, .precondition412, .proxyTransient: (w.nextProbeAt, w.remaining)
                }
                state = w.ctx.toWaiting(nextProbeAt: updatedNext, remainingSeconds: updatedRem, backoff: w.backoff)
                return [.cancelTickTimer, .startTickTimer(generation: gen)]
            }
            if var p = probingParts() {
                p.ctx.cadence = newCadence; state = p.ctx.toProbing(windowExpiredDuringProbe: p.expiredFlag)
            }
            return []

        case .updateKeepMacAwake(let awake):
            if case .armed(let g, let sched, let cad, let cands, let maxA, _, let s, let e, let rem) = state {
                state = .armed(generation: g, schedule: sched, cadence: cad, candidates: cands, maxAttempts: maxA, keepMacAwake: awake, windowStartAt: s, windowEndAt: e, remainingToStartSeconds: rem)
                return [.updateActivityMode(Self.activityMode(awake))]
            }
            if var w = waitingParts() {
                w.ctx.keepMacAwake = awake; state = w.ctx.toWaiting(nextProbeAt: w.nextProbeAt, remainingSeconds: w.remaining, backoff: w.backoff)
                return [.updateActivityMode(Self.activityMode(awake))]
            }
            if var p = probingParts() {
                p.ctx.keepMacAwake = awake; state = p.ctx.toProbing(windowExpiredDuringProbe: p.expiredFlag)
                return [.updateActivityMode(Self.activityMode(awake))]
            }
            return []

        case .reconcileClock(let reqGen, let now, let pipelineBusy, let calendar):
            if case .armed(let g, let sched, let cad, let cands, let maxA, let awake, let s, let e, _) = state {
                if let reqGen, reqGen != g { return [] }
                if now >= e {
                    return transitionExpiredWindow(mode: .windowed(sched), cadence: cad, candidates: cands, attemptsCompleted: 0, maxAttempts: maxA, keepMacAwake: awake, now: now, calendar: calendar)
                }
                if now >= s {
                    if !pipelineBusy {
                        return launchProbe(SniperContext(mode: .windowed(sched), cadence: cad, candidates: cands, maxAttempts: maxA, keepMacAwake: awake, windowEndAt: e))
                    }
                    state = .armed(generation: g, schedule: sched, cadence: cad, candidates: cands, maxAttempts: maxA, keepMacAwake: awake, windowStartAt: s, windowEndAt: e, remainingToStartSeconds: 1)
                    return []
                }
                state = .armed(generation: g, schedule: sched, cadence: cad, candidates: cands, maxAttempts: maxA, keepMacAwake: awake, windowStartAt: s, windowEndAt: e, remainingToStartSeconds: Self.positiveSecondsUntil(s, from: now))
                return []
            }
            if let w = waitingParts() {
                if let reqGen, reqGen != w.ctx.generation { return [] }
                if let endAt = w.ctx.windowEndAt, now >= endAt {
                    return transitionExpiredWindow(mode: w.ctx.mode, cadence: w.ctx.cadence, candidates: w.ctx.candidates, attemptsCompleted: w.ctx.attempt - 1, maxAttempts: w.ctx.maxAttempts, keepMacAwake: w.ctx.keepMacAwake, now: now, calendar: calendar)
                }
                if now >= w.nextProbeAt {
                    if !pipelineBusy { return launchProbe(w.ctx) }
                    state = w.ctx.toWaiting(nextProbeAt: w.nextProbeAt, remainingSeconds: 1, backoff: w.backoff)
                    return []
                }
                let target = w.ctx.windowEndAt.map { min($0, w.nextProbeAt) } ?? w.nextProbeAt
                state = w.ctx.toWaiting(nextProbeAt: w.nextProbeAt, remainingSeconds: Self.positiveSecondsUntil(target, from: now), backoff: w.backoff)
                return []
            }
            if let p = probingParts() {
                if let reqGen, reqGen != p.ctx.generation { return [] }
                if let endAt = p.ctx.windowEndAt, now >= endAt, !p.expiredFlag {
                    state = p.ctx.toProbing(windowExpiredDuringProbe: true)
                }
            }
            return []

        case .triggerNow(let now, let pipelineBusy, let calendar):
            guard let w = waitingParts() else { return [] }
            if let endAt = w.ctx.windowEndAt, now >= endAt {
                return transitionExpiredWindow(mode: w.ctx.mode, cadence: w.ctx.cadence, candidates: w.ctx.candidates, attemptsCompleted: w.ctx.attempt - 1, maxAttempts: w.ctx.maxAttempts, keepMacAwake: w.ctx.keepMacAwake, now: now, calendar: calendar)
            }
            return pipelineBusy ? [] : launchProbe(w.ctx)

        case .probeSucceeded(let gen):
            guard let p = probingParts(), gen == p.ctx.generation else { return [] }
            return stop(.acquired)

        case .probeOutcome(let gen, let outcome, let now, let jitterUnit, let calendar):
            guard var p = probingParts(), gen == p.ctx.generation else { return [] }
            if case .hardBlocked(let reason) = outcome { return stop(.hardBlocked(reason)) }
            if p.expiredFlag || (p.ctx.windowEndAt.map { now >= $0 } ?? false) {
                return transitionExpiredWindow(mode: p.ctx.mode, cadence: p.ctx.cadence, candidates: p.ctx.candidates, attemptsCompleted: p.ctx.attempt, maxAttempts: p.ctx.maxAttempts, keepMacAwake: p.ctx.keepMacAwake, now: now, calendar: calendar)
            }
            let safeIdx = p.ctx.safeIndex
            let attempt = p.ctx.attempt
            p.ctx.attempt = attempt + 1

            switch outcome {
            case .capacityMiss503:
                let next503 = consecutiveCapacity503 + 1
                if next503 >= Self.maxConsecutiveCapacity503 {
                    return stop(.hardBlocked(.capacity503CircuitBroken))
                }
                if attempt >= p.ctx.maxAttempts { return stop(.exhausted(attempts: attempt)) }
                consecutiveCapacity503 = next503
                p.ctx.candidateIndex = (safeIdx + 1) % p.ctx.candidates.count
                // Preserve 429/412 throttle/precondition streaks across 503s so interleaved 503s cannot evade circuit breakers;
                // only clear proxy errors because reaching Colab's 503 gateway proves proxy/network reachability.
                p.ctx.consecutiveProxyErr = 0
                return enterWaiting(
                    p.ctx,
                    delaySeconds: Self.capacity503DelaySeconds(baseCadence: p.ctx.cadence, consecutive503: next503, unitRandom: jitterUnit),
                    now: now,
                    backoff: .capacity503
                )

            case .acceleratorRejected400:
                consecutiveThrottleOrPrecondition = 0; consecutiveCapacity503 = 0
                let rejectedGPU = p.ctx.candidates[safeIdx].accelerator
                let remaining = p.ctx.candidates.filter { $0.accelerator != rejectedGPU }
                guard !remaining.isEmpty else { return stop(.hardBlocked(.acceleratorQuotaUnavailable)) }
                if attempt >= p.ctx.maxAttempts { return stop(.exhausted(attempts: attempt)) }
                p.ctx.candidates = remaining; p.ctx.candidateIndex = 0
                p.ctx.consecutive429 = 0; p.ctx.consecutive412 = 0; p.ctx.consecutiveProxyErr = 0
                return enterWaiting(p.ctx, delaySeconds: p.ctx.cadence.jitteredDelaySeconds(unitRandom: jitterUnit), now: now, backoff: .acceleratorFallback400)

            case .precondition412:
                consecutiveCapacity503 = 0
                let next412 = p.ctx.consecutive412 + 1
                let nextCombined = consecutiveThrottleOrPrecondition + 1
                if next412 >= Self.maxConsecutive412 || nextCombined >= Self.maxConsecutiveThrottleOrPrecondition {
                    return stop(.hardBlocked(.precondition412Exhausted))
                }
                if attempt >= p.ctx.maxAttempts { return stop(.exhausted(attempts: attempt)) }
                consecutiveThrottleOrPrecondition = nextCombined
                p.ctx.candidateIndex = (safeIdx + 1) % p.ctx.candidates.count
                p.ctx.consecutive429 = 0; p.ctx.consecutive412 = next412; p.ctx.consecutiveProxyErr = 0
                return enterWaiting(p.ctx, delaySeconds: next412 == 1 ? 180 : 360, now: now, backoff: .precondition412)

            case .rateLimited429(let retryAfter):
                consecutiveCapacity503 = 0
                let next429 = p.ctx.consecutive429 + 1
                let nextCombined = consecutiveThrottleOrPrecondition + 1
                if next429 >= Self.maxConsecutive429 || nextCombined >= Self.maxConsecutiveThrottleOrPrecondition {
                    return stop(.hardBlocked(.rateLimit429CircuitBroken))
                }
                if attempt >= p.ctx.maxAttempts { return stop(.exhausted(attempts: attempt)) }
                consecutiveThrottleOrPrecondition = nextCombined
                p.ctx.candidateIndex = safeIdx
                p.ctx.consecutive429 = next429; p.ctx.consecutive412 = 0; p.ctx.consecutiveProxyErr = 0
                return enterWaiting(p.ctx, delaySeconds: max(next429 == 1 ? 120 : 300, max(0, retryAfter ?? 0)), now: now, backoff: .rateLimit429(retryAfterSeconds: retryAfter))

            case .proxyOrBalanceTransient:
                consecutiveCapacity503 = 0
                let nextProxy = p.ctx.consecutiveProxyErr + 1
                if nextProxy >= Self.maxConsecutiveProxyErrors { return stop(.hardBlocked(.proxyUnavailable)) }
                if attempt >= p.ctx.maxAttempts { return stop(.exhausted(attempts: attempt)) }
                p.ctx.candidateIndex = safeIdx; p.ctx.consecutiveProxyErr = nextProxy
                return enterWaiting(p.ctx, delaySeconds: 60, now: now, backoff: .proxyTransient)

            case .hardBlocked:
                return []
            }

        case .cancel:
            if state.isActive { return stop(.cancelled) }
            guard case .stopped = state else { return [] }
            consecutiveThrottleOrPrecondition = 0; consecutiveCapacity503 = 0; state = .idle
            return [.cancelTickTimer, .updateActivityMode(.none)]

        case .dismissToIdle:
            guard case .stopped = state else { return [] }
            consecutiveThrottleOrPrecondition = 0; consecutiveCapacity503 = 0; state = .idle
            return [.cancelTickTimer, .updateActivityMode(.none)]
        }
    }
}

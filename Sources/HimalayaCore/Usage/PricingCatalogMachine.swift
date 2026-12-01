/// Typed failure categories for remote model pricing catalog refreshes.
public enum PricingRefreshFailureKind: String, Sendable, Equatable, Hashable, CaseIterable {
    case proxyBlockedFailClosed
    case networkError
    case httpError
    case responseTooLarge
    case invalidPayload
    case implausibleCatalog
}

/// Explicit non-recursive finite state machine governing the dynamic model pricing catalog lifecycle.
///
/// Key formal invariants (verified by `ExhaustiveBFSModelCheckerTests` & `specs/HimalayaMachines.tla`):
/// 1. Finite non-recursive baseline: `Baseline` holds at most 5 values (`bundledOnly` + 2 sources × 2 staleness flags).
/// 2. Single-flight refresh exclusion: neither `.autoRefreshRequested` nor `.forceRefreshRequested` emits
///    `.fetchRemote` while already `.refreshing`. Force requests coalesce into `pendingForce = true`.
/// 3. Remote baseline non-degradation: once `baseline` is `.remoteCached`, NO event EVER downgrades it
///    back to `.bundledOnly` (failures, implausible payloads, backoff, and expiry all preserve `.remoteCached`).
/// 4. Backoff compliance: `.autoRefreshRequested` in `.backoff` is strictly a no-op (never emits `.fetchRemote`).
/// 5. Force escape: `.forceRefreshRequested` from `.idle` or `.backoff` immediately triggers `.fetchRemote(force: true)`.
/// 6. Fresh cache short-circuit: `.autoRefreshRequested` in `.idle(.remoteCached(_, isStale: false))` is a no-op.
/// 7. 304 honesty: `.refreshNotModified` with `.bundledOnly` baseline NEVER fabricates `.remoteCached`.
/// 8. Effect soundness: `.fetchRemote` is emitted iff the resulting state is `.refreshing(_, pendingForce: false)`.
public struct PricingCatalogMachine: Sendable, Equatable, Hashable {
    public enum Baseline: Sendable, Equatable, Hashable {
        case bundledOnly
        case remoteCached(source: RemotePricingSource, isStale: Bool)

        public var remoteSource: RemotePricingSource? {
            if case .remoteCached(let source, _) = self {
                return source
            }
            return nil
        }

        public var isRemoteCached: Bool {
            remoteSource != nil
        }

        public var isStale: Bool {
            switch self {
            case .bundledOnly:
                return true
            case .remoteCached(_, let stale):
                return stale
            }
        }
    }

    public enum State: Sendable, Equatable, Hashable {
        case idle(Baseline)
        case refreshing(baseline: Baseline, pendingForce: Bool)
        case backoff(baseline: Baseline, reason: PricingRefreshFailureKind)

        public var baseline: Baseline {
            switch self {
            case .idle(let baseline):
                return baseline
            case .refreshing(let baseline, _):
                return baseline
            case .backoff(let baseline, _):
                return baseline
            }
        }

        public var isRefreshing: Bool {
            if case .refreshing = self { return true }
            return false
        }

        public var backoffReason: PricingRefreshFailureKind? {
            if case .backoff(_, let reason) = self { return reason }
            return nil
        }
    }

    public enum Event: Sendable, Equatable, Hashable {
        case hydratedFromDisk(source: RemotePricingSource, isStale: Bool)
        case cacheExpired
        case autoRefreshRequested
        case forceRefreshRequested
        case refreshSucceeded(source: RemotePricingSource)
        case refreshNotModified(source: RemotePricingSource)
        case refreshFailed(reason: PricingRefreshFailureKind)
        case backoffElapsed
    }

    public enum Effect: Sendable, Equatable, Hashable {
        case none
        case fetchRemote(force: Bool)
    }

    public private(set) var state: State

    public init(initialState: State = .idle(.bundledOnly)) {
        self.state = initialState
    }

    public var baseline: Baseline {
        state.baseline
    }

    public var isRefreshing: Bool {
        state.isRefreshing
    }

    public var backoffReason: PricingRefreshFailureKind? {
        state.backoffReason
    }

    @discardableResult
    public mutating func transition(event: Event) -> Effect {
        switch (state, event) {
        case (.idle, .hydratedFromDisk(let source, let isStale)):
            state = .idle(.remoteCached(source: source, isStale: isStale))
            return .none

        case (.refreshing, .hydratedFromDisk),
             (.backoff, .hydratedFromDisk):
            return .none

        case (.idle(.remoteCached(let source, false)), .cacheExpired):
            state = .idle(.remoteCached(source: source, isStale: true))
            return .none

        case (.refreshing(.remoteCached(let source, false), let pendingForce), .cacheExpired):
            state = .refreshing(baseline: .remoteCached(source: source, isStale: true), pendingForce: pendingForce)
            return .none

        case (.backoff(.remoteCached(let source, false), let reason), .cacheExpired):
            state = .backoff(baseline: .remoteCached(source: source, isStale: true), reason: reason)
            return .none

        case (_, .cacheExpired):
            return .none

        case (.idle(.bundledOnly), .autoRefreshRequested):
            state = .refreshing(baseline: .bundledOnly, pendingForce: false)
            return .fetchRemote(force: false)

        case (.idle(.remoteCached(let source, true)), .autoRefreshRequested):
            state = .refreshing(baseline: .remoteCached(source: source, isStale: true), pendingForce: false)
            return .fetchRemote(force: false)

        case (.idle(.remoteCached(_, false)), .autoRefreshRequested),
             (.refreshing, .autoRefreshRequested),
             (.backoff, .autoRefreshRequested):
            return .none

        case (.idle(let baseline), .forceRefreshRequested):
            state = .refreshing(baseline: baseline, pendingForce: false)
            return .fetchRemote(force: true)

        case (.backoff(let baseline, _), .forceRefreshRequested):
            state = .refreshing(baseline: baseline, pendingForce: false)
            return .fetchRemote(force: true)

        case (.refreshing(let baseline, _), .forceRefreshRequested):
            state = .refreshing(baseline: baseline, pendingForce: true)
            return .none

        case (.refreshing(_, let pendingForce), .refreshSucceeded(let source)):
            let nextBaseline: Baseline = .remoteCached(source: source, isStale: false)
            if pendingForce {
                state = .refreshing(baseline: nextBaseline, pendingForce: false)
                return .fetchRemote(force: true)
            } else {
                state = .idle(nextBaseline)
                return .none
            }

        case (.refreshing(let baseline, let pendingForce), .refreshNotModified(let source)):
            // 304 Not Modified refreshes staleness of an existing remote cache; it MUST NOT
            // fabricate a remote cache when baseline is `.bundledOnly`.
            let nextBaseline: Baseline = {
                switch baseline {
                case .bundledOnly:
                    return .bundledOnly
                case .remoteCached:
                    return .remoteCached(source: source, isStale: false)
                }
            }()
            if pendingForce {
                state = .refreshing(baseline: nextBaseline, pendingForce: false)
                return .fetchRemote(force: true)
            } else {
                state = .idle(nextBaseline)
                return .none
            }

        case (.refreshing(let baseline, let pendingForce), .refreshFailed(let reason)):
            if pendingForce {
                state = .refreshing(baseline: baseline, pendingForce: false)
                return .fetchRemote(force: true)
            } else {
                state = .backoff(baseline: baseline, reason: reason)
                return .none
            }

        case (.backoff(let baseline, _), .backoffElapsed):
            state = .idle(baseline)
            return .none

        case (.idle, .refreshSucceeded),
             (.idle, .refreshNotModified),
             (.idle, .refreshFailed),
             (.idle, .backoffElapsed),
             (.refreshing, .backoffElapsed),
             (.backoff, .refreshSucceeded),
             (.backoff, .refreshNotModified),
             (.backoff, .refreshFailed):
            return .none
        }
    }
}

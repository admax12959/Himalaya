/// Presence classification of the locally scanned usage snapshot.
/// Strictly finite (3 states) so `UsageTelemetryMachine` remains non-recursive and BFS-verifiable.
public enum SnapshotPresence: String, Sendable, Equatable, Hashable, CaseIterable {
    case none
    case empty
    case populated
}

/// Typed failure categories for local Antigravity telemetry scanning.
public enum UsageScanErrorKind: String, Sendable, Equatable, Hashable, CaseIterable {
    case directoryUnavailable
    case storageCorrupted
    case permissionDenied
    case ioFailure
}

/// Explicit finite state machine governing local Antigravity usage scanning.
///
/// Key formal invariants (verified by `ExhaustiveBFSModelCheckerTests` & `specs/HimalayaMachines.tla`):
/// 1. Single-flight scan exclusion: `.scanRequested` while `.scanning` NEVER emits `.startScan`;
///    instead it coalesces by setting `pendingRescan = true` while preserving `previous`.
/// 2. Snapshot preservation on failure: failing a scan NEVER erases a prior `.empty` or `.populated` snapshot.
/// 3. Non-empty ready invariant: `.ready(presence:)` NEVER holds `.none` (only `.empty` or `.populated`).
/// 4. Coalesced rescan consumption: completing a scan while `pendingRescan == true` immediately starts
///    exactly one follow-up scan (`pendingRescan` reset to `false`).
/// 5. Effect soundness: `.startScan` is emitted iff the resulting state is `.scanning(_, pendingRescan: false)`.
/// 6. Late completion immunity: `.scanSucceeded` / `.scanFailed` outside `.scanning` are pure no-ops.
public struct UsageTelemetryMachine: Sendable, Equatable, Hashable {
    public enum State: Sendable, Equatable, Hashable {
        case idle
        case scanning(previous: SnapshotPresence, pendingRescan: Bool)
        case ready(presence: SnapshotPresence)
        case failed(previous: SnapshotPresence, kind: UsageScanErrorKind)

        public var isScanning: Bool {
            if case .scanning = self { return true }
            return false
        }

        public var snapshotPresence: SnapshotPresence {
            switch self {
            case .idle:
                return .none
            case .scanning(let previous, _):
                return previous
            case .ready(let presence):
                return presence
            case .failed(let previous, _):
                return previous
            }
        }

        public var hasSnapshot: Bool {
            snapshotPresence != .none
        }

        public var errorKind: UsageScanErrorKind? {
            if case .failed(_, let kind) = self { return kind }
            return nil
        }
    }

    public enum Event: Sendable, Equatable, Hashable {
        case scanRequested
        case scanSucceeded(isEmpty: Bool)
        case scanFailed(kind: UsageScanErrorKind)
        case reset
    }

    public enum Effect: Sendable, Equatable, Hashable {
        case none
        case startScan
    }

    public private(set) var state: State

    public init(initialState: State = .idle) {
        if case .ready(.none) = initialState {
            self.state = .idle
        } else {
            self.state = initialState
        }
    }

    public var isScanning: Bool {
        state.isScanning
    }

    public var snapshotPresence: SnapshotPresence {
        state.snapshotPresence
    }

    public var hasSnapshot: Bool {
        state.hasSnapshot
    }

    public var errorKind: UsageScanErrorKind? {
        state.errorKind
    }

    @discardableResult
    public mutating func transition(event: Event) -> Effect {
        switch (state, event) {
        case (_, .reset):
            state = .idle
            return .none

        case (.idle, .scanRequested):
            state = .scanning(previous: .none, pendingRescan: false)
            return .startScan

        case (.ready(let presence), .scanRequested):
            state = .scanning(previous: presence, pendingRescan: false)
            return .startScan

        case (.failed(let previous, _), .scanRequested):
            state = .scanning(previous: previous, pendingRescan: false)
            return .startScan

        case (.scanning(let previous, _), .scanRequested):
            state = .scanning(previous: previous, pendingRescan: true)
            return .none

        case (.scanning(_, let pendingRescan), .scanSucceeded(let isEmpty)):
            let nextPresence: SnapshotPresence = isEmpty ? .empty : .populated
            if pendingRescan {
                state = .scanning(previous: nextPresence, pendingRescan: false)
                return .startScan
            } else {
                state = .ready(presence: nextPresence)
                return .none
            }

        case (.scanning(let previous, let pendingRescan), .scanFailed(let kind)):
            if pendingRescan {
                state = .scanning(previous: previous, pendingRescan: false)
                return .startScan
            } else {
                state = .failed(previous: previous, kind: kind)
                return .none
            }

        case (.idle, .scanSucceeded),
             (.idle, .scanFailed),
             (.ready, .scanSucceeded),
             (.ready, .scanFailed),
             (.failed, .scanSucceeded),
             (.failed, .scanFailed):
            return .none
        }
    }
}

public import Foundation
public import HimalayaCore
import os

/// Manages macOS `ProcessInfo` activity assertions for active GPU sniping windows.
///
/// Guarantees:
/// - Zero `launchctl`, `pmset`, or host-side daemon mutations.
/// - Zero token leaks across mode transitions, `.none`, and `deinit`.
/// - Thread-safe token book-keeping via `OSAllocatedUnfairLock` under `@MainActor` updates.
public final class SystemActivityAssertionManager: SystemActivityAsserting, @unchecked Sendable {
    public typealias BeginActivityHandler = @Sendable (ProcessInfo.ActivityOptions, String) -> any NSObjectProtocol
    public typealias EndActivityHandler = @Sendable (any NSObjectProtocol) -> Void

    private struct ActivityTokenBox: @unchecked Sendable {
        let raw: any NSObjectProtocol
    }

    private struct State: Sendable {
        var token: ActivityTokenBox?
        var mode: SystemActivityAssertionMode = .none
        var reason: String = ""
    }

    private let stateLock = OSAllocatedUnfairLock(initialState: State())
    private let beginActivity: BeginActivityHandler
    private let endActivity: EndActivityHandler

    public convenience init() {
        self.init(
            beginActivity: { options, reason in
                ProcessInfo.processInfo.beginActivity(options: options, reason: reason)
            },
            endActivity: { token in
                ProcessInfo.processInfo.endActivity(token)
            }
        )
    }

    init(
        beginActivity: @escaping BeginActivityHandler,
        endActivity: @escaping EndActivityHandler
    ) {
        self.beginActivity = beginActivity
        self.endActivity = endActivity
    }

    deinit {
        let oldToken = stateLock.withLock { st -> ActivityTokenBox? in
            let token = st.token
            st.token = nil
            st.mode = .none
            st.reason = ""
            return token
        }
        if let oldToken {
            endActivity(oldToken.raw)
        }
    }

    public var currentMode: SystemActivityAssertionMode {
        stateLock.withLock { $0.mode }
    }

    var hasActiveToken: Bool {
        stateLock.withLock { $0.token != nil }
    }

    public static func activityOptions(for mode: SystemActivityAssertionMode) -> ProcessInfo.ActivityOptions {
        switch mode {
        case .none:
            return []
        case .preventAppNap:
            return .userInitiated
        case .preventAppNapAndIdleSleep:
            return [.userInitiated, .idleSystemSleepDisabled]
        }
    }

    @MainActor
    public func updateActivity(mode: SystemActivityAssertionMode, reason: String) {
        let trimmedReason = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedReason = trimmedReason.isEmpty ? "Himalaya Compute Sniper" : trimmedReason

        let transition = stateLock.withLock { st -> (oldToken: ActivityTokenBox?, shouldBegin: Bool) in
            if mode == .none {
                let old = st.token
                st.token = nil
                st.mode = .none
                st.reason = ""
                return (old, false)
            }
            if st.mode == mode && st.reason == normalizedReason && st.token != nil {
                return (nil, false)
            }
            let old = st.token
            st.token = nil
            st.mode = .none
            st.reason = ""
            return (old, true)
        }

        if let oldToken = transition.oldToken {
            endActivity(oldToken.raw)
        }

        guard transition.shouldBegin else {
            return
        }

        let newToken = ActivityTokenBox(raw: beginActivity(Self.activityOptions(for: mode), normalizedReason))
        stateLock.withLock { st in
            st.token = newToken
            st.mode = mode
            st.reason = normalizedReason
        }
    }
}

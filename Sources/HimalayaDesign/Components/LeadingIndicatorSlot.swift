public import SwiftUI

// MARK: - Explicit 150ms Probing Reveal Phase (taskID-keyed anti-flicker gate)

/// Explicit 150ms anti-flicker reveal phase keyed by monotonic `taskID` / `runID`.
/// Prevents fast cancel-and-restart sequences from revealing a stale timer on a newer task.
/// Reserve this for non-`LeadingIndicatorSlot` status text or summary badges; `LeadingIndicatorSlot`
/// already applies its own single 150ms gate internally.
public enum ProbingRevealPhase: Equatable, Sendable {
    case hidden
    case waiting(taskID: UInt64)
    case revealed(taskID: UInt64)

    public func isRevealed(for taskID: UInt64) -> Bool {
        taskID != 0 && self == .revealed(taskID: taskID)
    }
}

// MARK: - Fixed 14×14pt Leading Indicator Slot (0px shift, 150ms anti-flicker gate)

/// Idle visual content rendered inside a fixed 14×14pt `LeadingIndicatorSlot`.
public enum LeadingIndicatorIdleContent: Sendable, Equatable {
    case none
    case symbol(name: String, size: CGFloat, color: Color? = nil)
    case dot(color: Color, diameter: CGFloat = 7)

    var occupiesSlotWhenIdle: Bool {
        switch self {
        case .none:
            return false
        case .symbol, .dot:
            return true
        }
    }
}

/// Fixed 14×14pt leading indicator slot that prevents `<150ms` reverse flicker and horizontal layout jitter.
/// - During the first `150ms` of `isLoading == true`, the idle icon or status dot stays in place undisturbed.
/// - After `150ms`, the same `14×14pt` slot transitions in-place to `ProgressView`.
/// - On confirmation, the same `14×14pt` slot transitions in-place to the checkmark icon.
public struct LeadingIndicatorSlot: View {
    public nonisolated static let slotSize: CGFloat = 14

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public let idleContent: LeadingIndicatorIdleContent
    public let isLoading: Bool
    public let isConfirmed: Bool
    public let checkmarkSize: CGFloat
    public let checkmarkColor: Color
    public let spinnerTint: Color?
    public let trailingSpacing: CGFloat

    @State private var spinnerPhase: SpinnerDelayPhase = .hidden

    private enum SpinnerDelayPhase: Equatable, Sendable {
        case hidden
        case waiting
        case visible
    }

    public enum ResolvedVisual: Equatable, Sendable {
        case spinner
        case confirmed
        case idle
        case empty
    }

    /// Pure visual precedence resolver for `LeadingIndicatorSlot` (unit-testable without hosting views).
    /// - Spinner only appears after the `150ms` anti-flicker delay has elapsed while `isLoading == true`.
    /// - During the initial `150ms` window, confirmation or idle content remains undisturbed in-place.
    public nonisolated static func resolveVisual(
        idleContent: LeadingIndicatorIdleContent,
        isLoading: Bool,
        isSpinnerDelayElapsed: Bool,
        isConfirmed: Bool
    ) -> ResolvedVisual {
        if isLoading, isSpinnerDelayElapsed {
            return .spinner
        }
        if isConfirmed {
            return .confirmed
        }
        if idleContent.occupiesSlotWhenIdle {
            return .idle
        }
        return .empty
    }

    private var resolvedVisual: ResolvedVisual {
        Self.resolveVisual(
            idleContent: idleContent,
            isLoading: isLoading,
            isSpinnerDelayElapsed: spinnerPhase == .visible,
            isConfirmed: isConfirmed
        )
    }

    public init(
        idleContent: LeadingIndicatorIdleContent,
        isLoading: Bool = false,
        isConfirmed: Bool = false,
        checkmarkSize: CGFloat = 12,
        checkmarkColor: Color,
        spinnerTint: Color? = nil,
        trailingSpacing: CGFloat = 0
    ) {
        self.idleContent = idleContent
        self.isLoading = isLoading
        self.isConfirmed = isConfirmed
        self.checkmarkSize = checkmarkSize
        self.checkmarkColor = checkmarkColor
        self.spinnerTint = spinnerTint
        self.trailingSpacing = trailingSpacing
    }

    public var body: some View {
        let visual = resolvedVisual

        ZStack {
            switch visual {
            case .spinner:
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.76)
                    .tint(spinnerTint)
            case .confirmed:
                HimalayaIcon("checkmark", size: checkmarkSize)
                    .foregroundStyle(checkmarkColor)
            case .idle:
                LeadingIdleIndicatorView(content: idleContent)
            case .empty:
                EmptyView()
            }
        }
        .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: visual)
        .frame(
            width: visual == .empty ? 0 : Self.slotSize,
            height: visual == .empty ? 0 : Self.slotSize
        )
        .padding(.trailing, visual == .empty ? 0 : trailingSpacing)
        .task(id: isLoading) {
            await updateSpinnerDelayPhase()
        }
    }

    private func updateSpinnerDelayPhase() async {
        guard isLoading else {
            spinnerPhase = .hidden
            return
        }
        spinnerPhase = .waiting
        do {
            try await Task.sleep(for: .milliseconds(150))
        } catch {
            return
        }
        if !Task.isCancelled && isLoading {
            spinnerPhase = .visible
        }
    }
}

private struct LeadingIdleIndicatorView: View {
    let content: LeadingIndicatorIdleContent

    var body: some View {
        switch content {
        case .none:
            EmptyView()
        case let .symbol(name, size, color):
            if let color {
                HimalayaIcon(name, size: size)
                    .foregroundStyle(color)
            } else {
                HimalayaIcon(name, size: size)
            }
        case let .dot(color, diameter):
            Circle()
                .fill(color)
                .frame(width: diameter, height: diameter)
        }
    }
}

// MARK: - Standalone Delayed Loading Spinner (150ms anti-flicker gate, fixed 14×14pt slot)

public struct DelayedLoadingSpinner: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public let isLoading: Bool
    public let tint: Color?

    @State private var phase: Phase = .hidden

    private enum Phase: Equatable, Sendable {
        case hidden
        case waiting
        case visible
    }

    public init(isLoading: Bool, tint: Color? = nil) {
        self.isLoading = isLoading
        self.tint = tint
    }

    public var body: some View {
        ZStack {
            if phase == .visible {
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.76)
                    .tint(tint)
            }
        }
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: phase)
        .frame(width: LeadingIndicatorSlot.slotSize, height: LeadingIndicatorSlot.slotSize)
        .task(id: isLoading) {
            await updatePhase()
        }
    }

    private func updatePhase() async {
        guard isLoading else {
            phase = .hidden
            return
        }
        phase = .waiting
        do {
            try await Task.sleep(for: .milliseconds(150))
        } catch {
            return
        }
        if !Task.isCancelled && isLoading {
            phase = .visible
        }
    }
}

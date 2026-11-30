public import SwiftUI

public enum FeatureDemoKind: Sendable, Equatable {
    case preLaunchGate
    case blockUDP
    case guardOriginalApp
}

/// Explicit finite state machine for hover/click progressive-disclosure popover triggers.
/// Eliminates dual-boolean conflicts: once `pinnedByClick`, hover-exit events are ignored until dismissed.
public enum PopoverTriggerState: Equatable, Sendable {
    case idle
    case hoverPresented
    case pinnedByClick

    public var isPresented: Bool {
        get { self != .idle }
        set {
            if !newValue {
                self = .idle
            } else if self == .idle {
                self = .pinnedByClick
            }
        }
    }

    public mutating func handle(_ event: PopoverTriggerEvent) {
        self = Self.next(from: self, on: event)
    }

    public static func next(
        from state: PopoverTriggerState,
        on event: PopoverTriggerEvent
    ) -> PopoverTriggerState {
        switch (state, event) {
        case (.idle, .hoverChanged(true)):
            return .hoverPresented
        case (.idle, .hoverChanged(false)), (.idle, .popoverDismissed):
            return .idle
        case (.idle, .clickToggled):
            return .pinnedByClick

        case (.hoverPresented, .hoverChanged(true)):
            return .hoverPresented
        case (.hoverPresented, .hoverChanged(false)), (.hoverPresented, .popoverDismissed):
            return .idle
        case (.hoverPresented, .clickToggled):
            return .pinnedByClick

        case (.pinnedByClick, .hoverChanged):
            return .pinnedByClick
        case (.pinnedByClick, .clickToggled), (.pinnedByClick, .popoverDismissed):
            return .idle
        }
    }
}

public enum PopoverTriggerEvent: Equatable, Sendable {
    case hoverChanged(Bool)
    case clickToggled
    case popoverDismissed
}

/// Progressive disclosure hover/click trigger that reveals a dark-surface animated mechanism popover.
public struct FeatureDemoTrigger: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme

    public let kind: FeatureDemoKind
    public let title: String
    public let subtitle: String

    @State private var triggerState: PopoverTriggerState = .idle

    public init(kind: FeatureDemoKind, title: String, subtitle: String) {
        self.kind = kind
        self.title = title
        self.subtitle = subtitle
    }

    public var body: some View {
        let isDark = colorScheme == .dark

        Button(action: handleClick) {
            HimalayaIcon("questionmark.circle", size: 13)
                .foregroundStyle(
                    triggerState.isPresented
                        ? HimalayaColor.textPrimary(isDark)
                        : HimalayaColor.textTertiary(isDark)
                )
                .frame(width: 24, height: 24)
                .frame(minWidth: HimalayaHitTarget.minimum, minHeight: HimalayaHitTarget.minimum)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .accessibilityLabel(title)
        .onHover(perform: handleHover)
        .popover(isPresented: $triggerState.isPresented, arrowEdge: .trailing) {
            FeatureDemoPopoverCard(kind: kind, title: title, subtitle: subtitle, accent: theme.accent)
        }
    }

    private func handleClick() {
        triggerState.handle(.clickToggled)
    }

    private func handleHover(_ hovering: Bool) {
        triggerState.handle(.hoverChanged(hovering))
    }
}

private struct FeatureDemoPopoverCard: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let kind: FeatureDemoKind
    let title: String
    let subtitle: String
    let accent: Color

    @State private var pulse = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Circle()
                    .fill(accent)
                    .frame(width: 7, height: 7)
                    .scaleEffect(pulse ? 1.25 : 0.9)
                Text(title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(Color.white)
            }

            FeatureDemoVisual(kind: kind, accent: accent, pulse: pulse)
                .frame(height: 54)
                .frame(maxWidth: .infinity)
                .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.10), lineWidth: 1)
                )

            Text(subtitle)
                .font(.system(size: 11.5))
                .foregroundStyle(Color.white.opacity(0.75))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(width: 256)
        .background(Color(red: 0.085, green: 0.095, blue: 0.120))
        .onAppear(perform: startPulseIfAllowed)
    }

    private func startPulseIfAllowed() {
        guard !reduceMotion else { return }
        withAnimation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true)) {
            pulse = true
        }
    }
}

private struct FeatureDemoVisual: View {
    let kind: FeatureDemoKind
    let accent: Color
    let pulse: Bool

    var body: some View {
        switch kind {
        case .preLaunchGate:
            HStack(spacing: 12) {
                FeatureDemoBadge(text: "APP", color: .white.opacity(0.85))
                Image(systemName: "arrow.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(accent)
                    .offset(x: pulse ? 2 : -2)
                FeatureDemoBadge(text: "SOCKS5 GATE", color: accent)
                Image(systemName: "checkmark.shield.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(Color(red: 0.25, green: 0.80, blue: 0.52))
            }
        case .blockUDP:
            HStack(spacing: 12) {
                FeatureDemoBadge(text: "UDP / QUIC", color: Color(red: 0.96, green: 0.41, blue: 0.41))
                Image(systemName: "xmark.octagon.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(Color(red: 0.96, green: 0.41, blue: 0.41))
                    .scaleEffect(pulse ? 1.08 : 0.95)
                FeatureDemoBadge(text: "EACCES", color: .white.opacity(0.72))
            }
        case .guardOriginalApp:
            HStack(spacing: 10) {
                FeatureDemoBadge(text: "ORIG", color: .white.opacity(0.65))
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(accent)
                FeatureDemoBadge(text: "ISOLATED", color: accent)
            }
        }
    }
}

private struct FeatureDemoBadge: View {
    let text: String
    let color: Color

    var body: some View {
        Text(verbatim: text)
            .font(.system(size: 10, weight: .semibold, design: .monospaced))
            .foregroundStyle(color)
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(color.opacity(0.14), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
    }
}

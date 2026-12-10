import Foundation
public import SwiftUI

// MARK: - Unified 24pt Read-Only Semantic Badge (HimalayaControlHeight.badge)

public enum HimalayaBadgeTone: Sendable, Equatable, Hashable {
    case neutral
    case green
    case amber
    case red
    case accent
}

public enum HimalayaBadgeLeading: Sendable, Equatable, Hashable {
    case none
    case dot(StatusDotTone)
    case symbol(String)
}

/// Unified 24pt read-only semantic badge with optional fixed 14×14pt leading indicator slot
/// (dot, system symbol, or 150ms delayed spinner). Never replaces interactive 34pt `StatusPill`.
public struct HimalayaBadge: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.himalayaTheme) private var theme

    public let text: String
    public let tone: HimalayaBadgeTone
    public let leading: HimalayaBadgeLeading
    public let isLoading: Bool
    public let monospaced: Bool

    public nonisolated init(
        _ text: String,
        tone: HimalayaBadgeTone = .neutral,
        leading: HimalayaBadgeLeading = .none,
        isLoading: Bool = false,
        monospaced: Bool = false
    ) {
        self.text = text
        self.tone = tone
        self.leading = leading
        self.isLoading = isLoading
        self.monospaced = monospaced
    }

    public var body: some View {
        let isDark = colorScheme == .dark
        let increasedContrast = colorSchemeContrast == .increased
        let shape = Capsule(style: .circular)
        let fgColor = foregroundColor(isDark: isDark)
        let bgColor = backgroundColor(isDark: isDark)
        let strokeColor = borderColor(isDark: isDark, increasedContrast: increasedContrast)
        let idleIndicator = resolvedIdleContent(isDark: isDark, foreground: fgColor)

        HStack(spacing: 0) {
            if isLoading || idleIndicator != .none {
                LeadingIndicatorSlot(
                    idleContent: idleIndicator,
                    isLoading: isLoading,
                    isConfirmed: false,
                    checkmarkSize: 10.5,
                    checkmarkColor: HimalayaColor.statusGreen(isDark),
                    spinnerTint: fgColor,
                    trailingSpacing: 4
                )
            }

            if monospaced {
                Text(verbatim: text)
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(fgColor)
                    .lineLimit(1)
            } else {
                Text(text)
                    .font(.system(size: 11, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(fgColor)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 9)
        .frame(height: HimalayaControlHeight.badge)
        .background(bgColor, in: shape)
        .overlay(shape.strokeBorder(strokeColor, lineWidth: 1).allowsHitTesting(false))
    }

    private func resolvedIdleContent(isDark: Bool, foreground: Color) -> LeadingIndicatorIdleContent {
        switch leading {
        case .none:
            return .none
        case .dot(let dotTone):
            return .dot(color: dotTone.color(isDark: isDark), diameter: 6)
        case .symbol(let name):
            return .symbol(name: name, size: 10.5, color: foreground)
        }
    }

    private func foregroundColor(isDark: Bool) -> Color {
        switch tone {
        case .neutral:
            return HimalayaColor.textSecondary(isDark)
        case .green:
            return HimalayaColor.statusGreen(isDark)
        case .amber:
            return HimalayaColor.statusAmber(isDark)
        case .red:
            return HimalayaColor.statusRed(isDark)
        case .accent:
            return theme.accent
        }
    }

    private func backgroundColor(isDark: Bool) -> Color {
        switch tone {
        case .neutral:
            return HimalayaColor.segmentedTrack(isDark)
        case .green:
            return HimalayaColor.statusGreen(isDark).opacity(isDark ? 0.14 : 0.10)
        case .amber:
            return HimalayaColor.statusAmber(isDark).opacity(isDark ? 0.16 : 0.11)
        case .red:
            return HimalayaColor.statusRed(isDark).opacity(isDark ? 0.15 : 0.10)
        case .accent:
            return theme.accent.opacity(isDark ? 0.15 : 0.10)
        }
    }

    private func borderColor(isDark: Bool, increasedContrast: Bool) -> Color {
        let boosted: Double = increasedContrast ? 0.50 : (isDark ? 0.32 : 0.26)
        switch tone {
        case .neutral:
            return HimalayaColor.borderSubtle(isDark, increasedContrast: increasedContrast)
        case .green:
            return HimalayaColor.statusGreen(isDark).opacity(boosted)
        case .amber:
            return HimalayaColor.statusAmber(isDark).opacity(boosted)
        case .red:
            return HimalayaColor.statusRed(isDark).opacity(boosted)
        case .accent:
            return theme.accent.opacity(boosted)
        }
    }
}

// MARK: - Unified 24pt Fixed-Width Latency Capsule (ProtocolBadge Family, Zero Jitter)

/// Compact 24pt neutral latency/status capsule belonging to the `ProtocolBadge` visual family.
/// Locks a minimum width (`defaultMinWidth = 82pt`) with centered dot + monospaced reading so
/// numeric updates (`<1 ms`, `10 ms`, `999 ms`, `1.2 s`, `— ms`) never shift sibling controls.
public struct HimalayaLatencyCapsule: View, Equatable, Sendable {
    public nonisolated static let defaultMinWidth: CGFloat = 82

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public let tone: StatusDotTone
    public let text: String
    public let isDimmed: Bool
    public let minWidth: CGFloat

    public nonisolated init(
        tone: StatusDotTone,
        text: String,
        isDimmed: Bool = false,
        minWidth: CGFloat = HimalayaLatencyCapsule.defaultMinWidth
    ) {
        self.tone = tone
        self.text = text
        self.isDimmed = isDimmed
        self.minWidth = minWidth
    }

    public nonisolated static func == (lhs: HimalayaLatencyCapsule, rhs: HimalayaLatencyCapsule) -> Bool {
        lhs.tone == rhs.tone
            && lhs.text == rhs.text
            && lhs.isDimmed == rhs.isDimmed
            && lhs.minWidth == rhs.minWidth
    }

    /// Formats a millisecond latency measurement into compact monospaced capsule notation.
    /// - `< 1`: `"<1 ms"`
    /// - `1..<1000`: `"\(ms) ms"`
    /// - `>= 1000`: `"X.Y s"` (POSIX decimal point)
    public nonisolated static func formatLatencyMs(_ ms: Int) -> String {
        if ms < 1 {
            return "<1 ms"
        }
        if ms < 1000 {
            return "\(ms) ms"
        }
        return String(format: "%.1f s", locale: Locale(identifier: "en_US_POSIX"), Double(ms) / 1000.0)
    }

    public var body: some View {
        let isDark = colorScheme == .dark
        let increasedContrast = colorSchemeContrast == .increased
        let shape = Capsule(style: .circular)
        let dotColor = tone.color(isDark: isDark)
        let textColor = tone == .neutral
            ? HimalayaColor.textSecondary(isDark)
            : HimalayaColor.textPrimary(isDark)

        HStack(spacing: 6) {
            Circle()
                .fill(dotColor)
                .frame(width: 6, height: 6)

            Text(verbatim: text)
                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                .monospacedDigit()
                .contentTransition(reduceMotion ? .identity : .numericText())
                .foregroundStyle(textColor)
                .lineLimit(1)
                .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: text)
        }
        .padding(.horizontal, 9)
        .frame(minWidth: minWidth, alignment: .center)
        .frame(height: HimalayaControlHeight.badge)
        .background(HimalayaColor.segmentedTrack(isDark), in: shape)
        .overlay(
            shape.strokeBorder(
                HimalayaColor.borderSubtle(isDark, increasedContrast: increasedContrast),
                lineWidth: 1
            )
            .allowsHitTesting(false)
        )
        .fixedSize(horizontal: true, vertical: false)
        .opacity(isDimmed ? HimalayaOpacity.disabled : 1.0)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isDimmed)
        .accessibilityElement(children: .combine)
    }
}

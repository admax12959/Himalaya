public import SwiftUI

// MARK: - Status Pill (34pt height, Capsule(style: .circular), fixed 14×14pt leading slot, click-to-probe + 1.2s ✓)

public enum StatusDotTone: Sendable, Equatable, Hashable {
    case green
    case amber
    case red
    case neutral

    public func color(isDark: Bool) -> Color {
        switch self {
        case .green: HimalayaColor.statusGreen(isDark)
        case .amber: HimalayaColor.statusAmber(isDark)
        case .red: HimalayaColor.statusRed(isDark)
        case .neutral: HimalayaColor.textTertiary(isDark)
        }
    }
}

public struct StatusPill: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public let tone: StatusDotTone
    public let text: String
    public let isLoading: Bool
    public let isConfirmed: Bool
    public let isDisabled: Bool
    public let compact: Bool
    public let action: (() -> Void)?

    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    public init(
        tone: StatusDotTone,
        text: String,
        isLoading: Bool = false,
        isConfirmed: Bool = false,
        isDisabled: Bool = false,
        compact: Bool = false,
        action: (() -> Void)? = nil
    ) {
        self.tone = tone
        self.text = text
        self.isLoading = isLoading
        self.isConfirmed = isConfirmed
        self.isDisabled = isDisabled
        self.compact = compact
        self.action = action
    }

    public var body: some View {
        let isDark = colorScheme == .dark
        let effectiveHovered = isHovered && !isDisabled && !isLoading

        if let action {
            Button {
                HimalayaHaptics.tap()
                action()
            } label: {
                StatusPillContent(
                    tone: tone,
                    text: text,
                    isLoading: isLoading,
                    isConfirmed: isConfirmed,
                    compact: compact,
                    isHovered: effectiveHovered,
                    isKeyboardFocused: isKeyboardFocused,
                    isDark: isDark
                )
            }
            .buttonStyle(HimalayaPressButtonStyle())
            .focusEffectDisabled()
            .focused($isFocused)
            .disabled(isDisabled || isLoading)
            .opacity(isDisabled && !isLoading ? HimalayaOpacity.disabled : 1.0)
            .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: effectiveHovered)
            .onHover { hovering in
                guard !isDisabled && !isLoading else {
                    isHovered = false
                    return
                }
                isHovered = hovering
            }
            .onChange(of: isFocused) { _, focused in
                isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
            }
        } else {
            StatusPillContent(
                tone: tone,
                text: text,
                isLoading: isLoading,
                isConfirmed: isConfirmed,
                compact: compact,
                isHovered: false,
                isKeyboardFocused: false,
                isDark: isDark
            )
        }
    }
}

private struct StatusPillContent: View {
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    let tone: StatusDotTone
    let text: String
    let isLoading: Bool
    let isConfirmed: Bool
    let compact: Bool
    let isHovered: Bool
    let isKeyboardFocused: Bool
    let isDark: Bool

    var body: some View {
        let shape = Capsule(style: .circular)
        let increasedContrast = colorSchemeContrast == .increased
        let dotColor = tone.color(isDark: isDark)

        HStack(spacing: 6) {
            LeadingIndicatorSlot(
                idleContent: .dot(color: dotColor, diameter: 7),
                isLoading: isLoading,
                isConfirmed: isConfirmed,
                checkmarkSize: 11,
                checkmarkColor: HimalayaColor.statusGreen(isDark)
            )
            Text(verbatim: text)
                .font(.system(size: 12.5, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(HimalayaColor.textPrimary(isDark))
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .padding(.horizontal, compact ? 10 : 12)
        .frame(minWidth: compact ? nil : 168, alignment: .leading)
        .frame(height: HimalayaControlHeight.standard)
        .background(
            isHovered
                ? HimalayaColor.controlSurfaceHover(isDark)
                : HimalayaColor.controlSurface(isDark),
            in: shape
        )
        .overlay(
            ZStack {
                shape.strokeBorder(
                    isConfirmed
                        ? HimalayaColor.statusGreen(isDark).opacity(0.65)
                        : HimalayaColor.borderControl(isDark, increasedContrast: increasedContrast),
                    lineWidth: 1
                )
                HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused)
            }
            .allowsHitTesting(false)
        )
        .frame(minHeight: HimalayaHitTarget.minimum)
        .contentShape(Rectangle())
    }
}

// MARK: - Protocol Read-Only Badge (24pt)

public struct ProtocolBadge: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    public let label: String
    public let reachable: Bool?

    public init(_ label: String, reachable: Bool?) {
        self.label = label
        self.reachable = reachable
    }

    public var body: some View {
        let isDark = colorScheme == .dark
        let increasedContrast = colorSchemeContrast == .increased
        let shape = Capsule(style: .circular)
        let dotColor: Color = switch reachable {
        case .some(true): HimalayaColor.statusGreen(isDark)
        case .some(false): HimalayaColor.statusRed(isDark)
        case .none: HimalayaColor.textTertiary(isDark)
        }

        HStack(spacing: 5) {
            Circle()
                .fill(dotColor)
                .frame(width: 6, height: 6)
            Text(verbatim: label)
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundStyle(HimalayaColor.textSecondary(isDark))
        }
        .padding(.horizontal, 9)
        .frame(height: HimalayaControlHeight.badge)
        .background(HimalayaColor.segmentedTrack(isDark), in: shape)
        .overlay(
            shape.strokeBorder(
                HimalayaColor.borderSubtle(isDark, increasedContrast: increasedContrast),
                lineWidth: 1
            )
            .allowsHitTesting(false)
        )
    }
}

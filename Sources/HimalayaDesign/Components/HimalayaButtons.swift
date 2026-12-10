public import SwiftUI

// MARK: - Primary Button (34pt standard / 40pt hero, visual frame separated from 44pt hit target)

public enum HimalayaPrimaryButtonSize: Sendable, Equatable {
    case standard
    case hero

    public var visualHeight: CGFloat {
        switch self {
        case .standard: return HimalayaControlHeight.standard
        case .hero: return HimalayaControlHeight.hero
        }
    }
}

public struct HimalayaPrimaryButton: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public let title: String
    public let systemImage: String?
    public let size: HimalayaPrimaryButtonSize
    public let isLoading: Bool
    public let isConfirmed: Bool
    public let isDisabled: Bool
    public let fullWidth: Bool
    public let action: () -> Void

    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    private var iconSize: CGFloat {
        size == .hero ? 14 : 12
    }

    public init(
        _ title: String,
        systemImage: String? = nil,
        size: HimalayaPrimaryButtonSize = .standard,
        isLoading: Bool = false,
        isConfirmed: Bool = false,
        isDisabled: Bool = false,
        fullWidth: Bool = false,
        action: @escaping () -> Void
    ) {
        self.title = title
        self.systemImage = systemImage
        self.size = size
        self.isLoading = isLoading
        self.isConfirmed = isConfirmed
        self.isDisabled = isDisabled
        self.fullWidth = fullWidth
        self.action = action
    }

    public var body: some View {
        let isDark = colorScheme == .dark
        let shape = RoundedRectangle(cornerRadius: HimalayaRadius.control, style: .continuous)
        let fillColor = isConfirmed ? HimalayaColor.statusGreen(isDark) : theme.accent
        let fgColor = isConfirmed ? Color.white : theme.accentForeground
        let effectiveHovered = isHovered && !isDisabled && !isLoading
        let idleIndicator: LeadingIndicatorIdleContent = systemImage.map {
            .symbol(name: $0, size: iconSize)
        } ?? .none

        Button(action: triggerAction) {
            HStack(spacing: 0) {
                LeadingIndicatorSlot(
                    idleContent: idleIndicator,
                    isLoading: isLoading,
                    isConfirmed: isConfirmed,
                    checkmarkSize: iconSize,
                    checkmarkColor: Color.white,
                    spinnerTint: fgColor,
                    trailingSpacing: 6
                )
                Text(title)
                    .font(.system(size: size == .hero ? 14 : 13, weight: .semibold))
                    .fixedSize(horizontal: true, vertical: false)
            }
            .foregroundStyle(fgColor)
            .padding(.horizontal, size == .hero ? 18 : 14)
            .frame(maxWidth: fullWidth ? .infinity : nil)
            .frame(height: size.visualHeight)
            .background(fillColor.opacity(effectiveHovered ? 0.92 : 1.0), in: shape)
            .overlay(
                ZStack {
                    shape.strokeBorder(Color.white.opacity(isDark ? 0.14 : 0.22), lineWidth: 1)
                    HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused, isSolidSurface: true)
                }
                .allowsHitTesting(false)
            )
            .frame(minHeight: HimalayaHitTarget.minimum)
            .contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .focusEffectDisabled()
        .focused($isFocused)
        .disabled(isDisabled || isLoading)
        .opacity(isDisabled && !isLoading && !isConfirmed ? HimalayaOpacity.disabled : 1.0)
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
    }

    private func triggerAction() {
        HimalayaHaptics.tap()
        action()
    }
}

// MARK: - Secondary Button (34pt visual height, 44pt invisible hit target, in-place ✓ confirmation)

public struct HimalayaSecondaryButton: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public let title: String
    public let systemImage: String?
    public let isLoading: Bool
    public let isConfirmed: Bool
    public let isDisabled: Bool
    public let fullWidth: Bool
    public let action: () -> Void

    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    public init(
        _ title: String,
        systemImage: String? = nil,
        isLoading: Bool = false,
        isConfirmed: Bool = false,
        isDisabled: Bool = false,
        fullWidth: Bool = false,
        action: @escaping () -> Void
    ) {
        self.title = title
        self.systemImage = systemImage
        self.isLoading = isLoading
        self.isConfirmed = isConfirmed
        self.isDisabled = isDisabled
        self.fullWidth = fullWidth
        self.action = action
    }

    public var body: some View {
        let isDark = colorScheme == .dark
        let increasedContrast = colorSchemeContrast == .increased
        let shape = RoundedRectangle(cornerRadius: HimalayaRadius.control, style: .continuous)
        let green = HimalayaColor.statusGreen(isDark)
        let effectiveHovered = isHovered && !isDisabled && !isLoading
        let idleIndicator: LeadingIndicatorIdleContent = systemImage.map {
            .symbol(name: $0, size: 12, color: HimalayaColor.textSecondary(isDark))
        } ?? .none

        Button(action: triggerAction) {
            HStack(spacing: 0) {
                LeadingIndicatorSlot(
                    idleContent: idleIndicator,
                    isLoading: isLoading,
                    isConfirmed: isConfirmed,
                    checkmarkSize: 12,
                    checkmarkColor: green,
                    trailingSpacing: 6
                )
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                    .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, 12)
            .frame(maxWidth: fullWidth ? .infinity : nil)
            .frame(height: HimalayaControlHeight.standard)
            .background(
                effectiveHovered
                    ? HimalayaColor.controlSurfaceHover(isDark)
                    : HimalayaColor.controlSurface(isDark),
                in: shape
            )
            .overlay(
                ZStack {
                    shape.strokeBorder(
                        isConfirmed
                            ? green.opacity(0.65)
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
        .buttonStyle(HimalayaPressButtonStyle())
        .focusEffectDisabled()
        .focused($isFocused)
        .disabled(isDisabled || isLoading)
        .opacity(isDisabled && !isLoading && !isConfirmed ? HimalayaOpacity.disabled : 1.0)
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
    }

    private func triggerAction() {
        HimalayaHaptics.tap()
        action()
    }
}

// MARK: - Quick Fill Pill Button (equal-width action pills, 34pt height, 1.2s ✓ :port confirmation)

public struct QuickFillPillButton: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public let title: String
    public let confirmedLabel: String?
    public let systemImage: String
    public let isLoading: Bool
    public let isConfirmed: Bool
    public let isDisabled: Bool
    public let action: () -> Void

    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    public init(
        _ title: String,
        confirmedLabel: String? = nil,
        systemImage: String,
        isLoading: Bool = false,
        isConfirmed: Bool = false,
        isDisabled: Bool = false,
        action: @escaping () -> Void
    ) {
        self.title = title
        self.confirmedLabel = confirmedLabel
        self.systemImage = systemImage
        self.isLoading = isLoading
        self.isConfirmed = isConfirmed
        self.isDisabled = isDisabled
        self.action = action
    }

    public var body: some View {
        let isDark = colorScheme == .dark
        let increasedContrast = colorSchemeContrast == .increased
        let shape = RoundedRectangle(cornerRadius: HimalayaRadius.control, style: .continuous)
        let green = HimalayaColor.statusGreen(isDark)
        let effectiveHovered = isHovered && !isDisabled && !isLoading

        Button(action: triggerAction) {
            HStack(spacing: 6) {
                LeadingIndicatorSlot(
                    idleContent: .symbol(
                        name: systemImage,
                        size: 12,
                        color: HimalayaColor.textSecondary(isDark)
                    ),
                    isLoading: isLoading,
                    isConfirmed: isConfirmed,
                    checkmarkSize: 12,
                    checkmarkColor: green
                )

                if isConfirmed, let confirmedLabel {
                    Text(verbatim: confirmedLabel)
                        .font(.system(size: 13, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(green)
                        .fixedSize(horizontal: true, vertical: false)
                } else {
                    Text(title)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(HimalayaColor.textPrimary(isDark))
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 10)
            .frame(height: HimalayaControlHeight.standard)
            .background(
                effectiveHovered
                    ? HimalayaColor.controlSurfaceHover(isDark)
                    : HimalayaColor.controlSurface(isDark),
                in: shape
            )
            .overlay(
                ZStack {
                    shape.strokeBorder(
                        isConfirmed
                            ? green.opacity(0.70)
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
        .buttonStyle(HimalayaPressButtonStyle())
        .focusEffectDisabled()
        .focused($isFocused)
        .disabled(isDisabled || isLoading)
        .opacity(isDisabled && !isLoading && !isConfirmed ? HimalayaOpacity.disabled : 1.0)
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
    }

    private func triggerAction() {
        HimalayaHaptics.tap()
        action()
    }
}

// MARK: - Icon Action Button (34pt visual, 44pt invisible hit target, 150ms delayed spinner & in-place ✓ confirmation)

public struct HimalayaIconButton: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public let systemImage: String
    public let helpText: String
    public let isLoading: Bool
    public let isConfirmed: Bool
    public let isDisabled: Bool
    public let action: () -> Void

    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    public init(
        systemImage: String,
        helpText: String,
        isLoading: Bool = false,
        isConfirmed: Bool = false,
        isDisabled: Bool = false,
        action: @escaping () -> Void
    ) {
        self.systemImage = systemImage
        self.helpText = helpText
        self.isLoading = isLoading
        self.isConfirmed = isConfirmed
        self.isDisabled = isDisabled
        self.action = action
    }

    public var body: some View {
        let isDark = colorScheme == .dark
        let increasedContrast = colorSchemeContrast == .increased
        let shape = RoundedRectangle(cornerRadius: HimalayaRadius.control, style: .continuous)
        let green = HimalayaColor.statusGreen(isDark)
        let effectiveHovered = isHovered && !isDisabled && !isLoading

        Button(action: triggerAction) {
            LeadingIndicatorSlot(
                idleContent: .symbol(
                    name: systemImage,
                    size: 12.5,
                    color: HimalayaColor.textSecondary(isDark)
                ),
                isLoading: isLoading,
                isConfirmed: isConfirmed,
                checkmarkSize: 12.5,
                checkmarkColor: green,
                trailingSpacing: 0
            )
            .frame(width: HimalayaControlHeight.standard, height: HimalayaControlHeight.standard)
            .background(
                effectiveHovered
                    ? HimalayaColor.controlSurfaceHover(isDark)
                    : HimalayaColor.controlSurface(isDark),
                in: shape
            )
            .overlay(
                ZStack {
                    shape.strokeBorder(
                        isConfirmed
                            ? green.opacity(0.65)
                            : HimalayaColor.borderControl(isDark, increasedContrast: increasedContrast),
                        lineWidth: 1
                    )
                    HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused)
                }
                .allowsHitTesting(false)
            )
            .frame(minWidth: HimalayaHitTarget.minimum, minHeight: HimalayaHitTarget.minimum)
            .contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .focusEffectDisabled()
        .focused($isFocused)
        .disabled(isDisabled || isLoading)
        .opacity(isDisabled && !isLoading && !isConfirmed ? HimalayaOpacity.disabled : 1.0)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: effectiveHovered)
        .accessibilityLabel(helpText)
        .help(helpText)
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
    }

    private func triggerAction() {
        HimalayaHaptics.tap()
        action()
    }
}

// MARK: - Menu Button (34pt height, .menuStyle(.button) + .menuIndicator(.hidden) to prevent double chevron)

public struct HimalayaMenuButton<MenuContent: View>: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public let title: String
    public let truncationMode: Text.TruncationMode
    public let isDisabled: Bool
    private let menuContent: MenuContent

    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    public init(
        _ title: String,
        truncationMode: Text.TruncationMode = .tail,
        isDisabled: Bool = false,
        @ViewBuilder content: () -> MenuContent
    ) {
        self.title = title
        self.truncationMode = truncationMode
        self.isDisabled = isDisabled
        self.menuContent = content()
    }

    public var body: some View {
        let isDark = colorScheme == .dark
        let increasedContrast = colorSchemeContrast == .increased
        let shape = RoundedRectangle(cornerRadius: HimalayaRadius.control, style: .continuous)
        let effectiveHovered = isHovered && !isDisabled

        Menu {
            menuContent
        } label: {
            HStack(spacing: 8) {
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                    .lineLimit(1)
                    .truncationMode(truncationMode)
                Spacer(minLength: 4)
                HimalayaIcon("chevron.up.chevron.down", size: 10.5)
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 11)
            .frame(height: HimalayaControlHeight.standard)
            .background(
                effectiveHovered
                    ? HimalayaColor.controlSurfaceHover(isDark)
                    : HimalayaColor.controlSurface(isDark),
                in: shape
            )
            .overlay(
                ZStack {
                    shape.strokeBorder(
                        HimalayaColor.borderControl(isDark, increasedContrast: increasedContrast),
                        lineWidth: 1
                    )
                    HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused)
                }
                .allowsHitTesting(false)
            )
            .frame(minHeight: HimalayaHitTarget.minimum)
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(HimalayaPressButtonStyle())
        .focusEffectDisabled()
        .focused($isFocused)
        .disabled(isDisabled)
        .opacity(isDisabled ? HimalayaOpacity.disabled : 1.0)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: effectiveHovered)
        .accessibilityLabel(title)
        .onHover { hovering in
            guard !isDisabled else {
                isHovered = false
                return
            }
            isHovered = hovering
        }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }
}

// MARK: - Icon Menu Button (34pt visual, 44pt invisible hit target, .menuStyle(.button) + .menuIndicator(.hidden))

public struct HimalayaIconMenuButton<MenuContent: View>: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public let systemImage: String
    public let helpText: String
    public let isDisabled: Bool
    private let menuContent: MenuContent

    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    public init(
        systemImage: String,
        helpText: String,
        isDisabled: Bool = false,
        @ViewBuilder content: () -> MenuContent
    ) {
        self.systemImage = systemImage
        self.helpText = helpText
        self.isDisabled = isDisabled
        self.menuContent = content()
    }

    public var body: some View {
        let isDark = colorScheme == .dark
        let increasedContrast = colorSchemeContrast == .increased
        let shape = RoundedRectangle(cornerRadius: HimalayaRadius.control, style: .continuous)
        let effectiveHovered = isHovered && !isDisabled

        Menu {
            menuContent
        } label: {
            HimalayaIcon(systemImage, size: 12.5)
                .foregroundStyle(HimalayaColor.textSecondary(isDark))
                .frame(width: HimalayaControlHeight.standard, height: HimalayaControlHeight.standard)
                .background(
                    effectiveHovered
                        ? HimalayaColor.controlSurfaceHover(isDark)
                        : HimalayaColor.controlSurface(isDark),
                    in: shape
                )
                .overlay(
                    ZStack {
                        shape.strokeBorder(
                            HimalayaColor.borderControl(isDark, increasedContrast: increasedContrast),
                            lineWidth: 1
                        )
                        HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused)
                    }
                    .allowsHitTesting(false)
                )
                .frame(minWidth: HimalayaHitTarget.minimum, minHeight: HimalayaHitTarget.minimum)
                .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(HimalayaPressButtonStyle())
        .focusEffectDisabled()
        .focused($isFocused)
        .disabled(isDisabled)
        .opacity(isDisabled ? HimalayaOpacity.disabled : 1.0)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: effectiveHovered)
        .accessibilityLabel(helpText)
        .help(helpText)
        .onHover { hovering in
            guard !isDisabled else {
                isHovered = false
                return
            }
            isHovered = hovering
        }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }
}

// MARK: - Destructive Button (34pt visual height, 44pt invisible hit target)

public enum HimalayaDestructiveButtonStyle: Sendable, Equatable {
    case solid
    case subtle
}

public struct HimalayaDestructiveButton: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public let title: String
    public let systemImage: String?
    public let prominence: HimalayaDestructiveButtonStyle
    public let isLoading: Bool
    public let isDisabled: Bool
    public let fullWidth: Bool
    public let action: () -> Void

    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    public init(
        _ title: String,
        systemImage: String? = nil,
        prominence: HimalayaDestructiveButtonStyle = .solid,
        isLoading: Bool = false,
        isDisabled: Bool = false,
        fullWidth: Bool = false,
        action: @escaping () -> Void
    ) {
        self.title = title
        self.systemImage = systemImage
        self.prominence = prominence
        self.isLoading = isLoading
        self.isDisabled = isDisabled
        self.fullWidth = fullWidth
        self.action = action
    }

    public var body: some View {
        let isDark = colorScheme == .dark
        let shape = RoundedRectangle(cornerRadius: HimalayaRadius.control, style: .continuous)
        let red = HimalayaColor.statusRed(isDark)
        let fgColor: Color = prominence == .solid ? Color.white : red
        let effectiveHovered = isHovered && !isDisabled && !isLoading
        let bgColor: Color = switch prominence {
        case .solid:
            red.opacity(effectiveHovered ? 0.88 : 1.0)
        case .subtle:
            red.opacity(effectiveHovered ? (isDark ? 0.22 : 0.14) : (isDark ? 0.14 : 0.08))
        }
        let borderColor: Color = switch prominence {
        case .solid:
            Color.white.opacity(isDark ? 0.14 : 0.22)
        case .subtle:
            red.opacity(isDark ? 0.36 : 0.28)
        }
        let idleIndicator: LeadingIndicatorIdleContent = systemImage.map {
            .symbol(name: $0, size: 12, color: fgColor)
        } ?? .none

        Button(action: triggerAction) {
            HStack(spacing: 0) {
                LeadingIndicatorSlot(
                    idleContent: idleIndicator,
                    isLoading: isLoading,
                    isConfirmed: false,
                    checkmarkSize: 12,
                    checkmarkColor: fgColor,
                    spinnerTint: fgColor,
                    trailingSpacing: 6
                )
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(fgColor)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, 14)
            .frame(maxWidth: fullWidth ? .infinity : nil)
            .frame(height: HimalayaControlHeight.standard)
            .background(bgColor, in: shape)
            .overlay(
                ZStack {
                    shape.strokeBorder(borderColor, lineWidth: 1)
                    HimalayaFocusRing(
                        shape: shape,
                        isVisible: isKeyboardFocused,
                        isSolidSurface: prominence == .solid
                    )
                }
                .allowsHitTesting(false)
            )
            .frame(minHeight: HimalayaHitTarget.minimum)
            .contentShape(Rectangle())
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
    }

    private func triggerAction() {
        HimalayaHaptics.tap()
        action()
    }
}

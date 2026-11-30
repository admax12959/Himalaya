public import SwiftUI
import AppKit

// MARK: - Native macOS Haptics

public enum HimalayaHaptics {
    @MainActor
    public static func tap() {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
    }

    @MainActor
    public static func snap() {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
    }
}

// MARK: - Tactile Press Button Style (transform + opacity only, NO .brightness)

public struct HimalayaPressButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init() {}

    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.965 : 1.0)
            .offset(y: configuration.isPressed ? 0.75 : 0.0)
            .opacity(configuration.isPressed ? 0.86 : 1.0)
            .animation(HimalayaMotion.press(reduceMotion: reduceMotion), value: configuration.isPressed)
    }
}

// MARK: - Delayed Loading Spinner (150ms anti-flicker gate)

public struct DelayedLoadingSpinner: View {
    public let isLoading: Bool
    public let tint: Color?

    @State private var visible = false

    public init(isLoading: Bool, tint: Color? = nil) {
        self.isLoading = isLoading
        self.tint = tint
    }

    public var body: some View {
        Group {
            if visible {
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.76)
                    .frame(width: 14, height: 14)
                    .tint(tint)
            }
        }
        .task(id: isLoading) {
            if isLoading {
                try? await Task.sleep(for: .milliseconds(150))
                if !Task.isCancelled && isLoading {
                    visible = true
                }
            } else {
                visible = false
            }
        }
    }
}

// MARK: - Concentric Card (outer = inner + padding = 20pt, top specular hairline)

public struct ConcentricCard<Content: View>: View {
    private let content: Content
    @Environment(\.colorScheme) private var colorScheme

    public init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    public var body: some View {
        let isDark = colorScheme == .dark
        let outerShape = RoundedRectangle(cornerRadius: HimalayaRadius.cardOuter, style: .continuous)

        VStack(alignment: .leading, spacing: 0) {
            content
        }
        .padding(HimalayaRadius.cardPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(HimalayaColor.cardSurface(isDark), in: outerShape)
        .overlay(
            outerShape
                .strokeBorder(HimalayaColor.borderSubtle(isDark), lineWidth: 1)
        )
        .overlay(alignment: .top) {
            Rectangle()
                .fill(HimalayaColor.topSpecular(isDark))
                .frame(height: 1)
                .padding(.horizontal, HimalayaRadius.cardOuter)
                .allowsHitTesting(false)
        }
        .shadow(
            color: Color.black.opacity(isDark ? 0.24 : 0.045),
            radius: isDark ? 8 : 6,
            x: 0,
            y: isDark ? 3 : 2
        )
    }
}

// MARK: - Section Header

public struct HimalayaSectionHeader: View {
    public let index: String
    public let title: String

    @Environment(\.colorScheme) private var colorScheme

    public init(index: String, title: String) {
        self.index = index
        self.title = title
    }

    public var body: some View {
        let isDark = colorScheme == .dark
        HStack(spacing: 6) {
            Text(verbatim: index)
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundStyle(HimalayaColor.textTertiary(isDark))
            Text(verbatim: "·")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(HimalayaColor.textTertiary(isDark))
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(HimalayaColor.textSecondary(isDark))
        }
        .padding(.horizontal, 4)
        .padding(.bottom, 8)
    }
}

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
    public let title: String
    public let systemImage: String?
    public let size: HimalayaPrimaryButtonSize
    public let isLoading: Bool
    public let isConfirmed: Bool
    public let isDisabled: Bool
    public let action: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme
    @State private var isHovered = false

    public init(
        _ title: String,
        systemImage: String? = nil,
        size: HimalayaPrimaryButtonSize = .standard,
        isLoading: Bool = false,
        isConfirmed: Bool = false,
        isDisabled: Bool = false,
        action: @escaping () -> Void
    ) {
        self.title = title
        self.systemImage = systemImage
        self.size = size
        self.isLoading = isLoading
        self.isConfirmed = isConfirmed
        self.isDisabled = isDisabled
        self.action = action
    }

    public var body: some View {
        let isDark = colorScheme == .dark
        let shape = RoundedRectangle(cornerRadius: HimalayaRadius.control, style: .continuous)
        let fillColor = isConfirmed ? HimalayaColor.statusGreen(isDark) : theme.accent
        let fgColor = isConfirmed ? Color.white : theme.accentForeground

        Button {
            HimalayaHaptics.tap()
            action()
        } label: {
            HStack(spacing: 6) {
                if isLoading {
                    DelayedLoadingSpinner(isLoading: true, tint: fgColor)
                } else if isConfirmed {
                    HimalayaIcon("checkmark", size: size == .hero ? 14 : 12)
                        .foregroundStyle(Color.white)
                } else if let systemImage {
                    HimalayaIcon(systemImage, size: size == .hero ? 14 : 12)
                }
                Text(title)
                    .font(.system(size: size == .hero ? 14 : 13, weight: .semibold))
                    .fixedSize(horizontal: true, vertical: false)
            }
            .foregroundStyle(fgColor)
            .padding(.horizontal, size == .hero ? 18 : 14)
            .frame(height: size.visualHeight)
            .background(fillColor.opacity(isHovered ? 0.92 : 1.0), in: shape)
            .overlay(shape.strokeBorder(Color.white.opacity(isDark ? 0.14 : 0.22), lineWidth: 1))
            .frame(minHeight: HimalayaHitTarget.minimum)
            .contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .focusEffectDisabled()
        .disabled(isDisabled || isLoading)
        .opacity(isDisabled && !isLoading ? 0.48 : 1.0)
        .onHover { isHovered = $0 }
    }
}

// MARK: - Secondary Button (34pt visual height, 44pt invisible hit target, in-place ✓ confirmation)

public struct HimalayaSecondaryButton: View {
    public let title: String
    public let systemImage: String?
    public let isLoading: Bool
    public let isConfirmed: Bool
    public let isDisabled: Bool
    public let action: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovered = false

    public init(
        _ title: String,
        systemImage: String? = nil,
        isLoading: Bool = false,
        isConfirmed: Bool = false,
        isDisabled: Bool = false,
        action: @escaping () -> Void
    ) {
        self.title = title
        self.systemImage = systemImage
        self.isLoading = isLoading
        self.isConfirmed = isConfirmed
        self.isDisabled = isDisabled
        self.action = action
    }

    public var body: some View {
        let isDark = colorScheme == .dark
        let shape = RoundedRectangle(cornerRadius: HimalayaRadius.control, style: .continuous)
        let green = HimalayaColor.statusGreen(isDark)

        Button {
            HimalayaHaptics.tap()
            action()
        } label: {
            HStack(spacing: 6) {
                if isLoading {
                    DelayedLoadingSpinner(isLoading: true)
                } else if isConfirmed {
                    HimalayaIcon("checkmark", size: 12)
                        .foregroundStyle(green)
                } else if let systemImage {
                    HimalayaIcon(systemImage, size: 12)
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                }
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                    .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, 12)
            .frame(height: HimalayaControlHeight.standard)
            .background(
                isHovered ? HimalayaColor.hoverNeutral(isDark) : HimalayaColor.controlSurface(isDark),
                in: shape
            )
            .overlay(
                shape.strokeBorder(
                    isConfirmed ? green.opacity(0.65) : HimalayaColor.borderControl(isDark),
                    lineWidth: 1
                )
            )
            .frame(minHeight: HimalayaHitTarget.minimum)
            .contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .focusEffectDisabled()
        .disabled(isDisabled || isLoading)
        .opacity(isDisabled && !isLoading ? 0.48 : 1.0)
        .onHover { isHovered = $0 }
    }
}

// MARK: - Quick Fill Pill Button (equal-width action pills, 34pt height, 1.2s ✓ :port confirmation)

public struct QuickFillPillButton: View {
    public let title: String
    public let confirmedLabel: String?
    public let systemImage: String
    public let isLoading: Bool
    public let isConfirmed: Bool
    public let action: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovered = false

    public init(
        _ title: String,
        confirmedLabel: String? = nil,
        systemImage: String,
        isLoading: Bool = false,
        isConfirmed: Bool = false,
        action: @escaping () -> Void
    ) {
        self.title = title
        self.confirmedLabel = confirmedLabel
        self.systemImage = systemImage
        self.isLoading = isLoading
        self.isConfirmed = isConfirmed
        self.action = action
    }

    public var body: some View {
        let isDark = colorScheme == .dark
        let shape = RoundedRectangle(cornerRadius: HimalayaRadius.control, style: .continuous)
        let green = HimalayaColor.statusGreen(isDark)

        Button {
            HimalayaHaptics.tap()
            action()
        } label: {
            HStack(spacing: 6) {
                if isLoading {
                    DelayedLoadingSpinner(isLoading: true)
                } else if isConfirmed {
                    HimalayaIcon("checkmark", size: 12)
                        .foregroundStyle(green)
                } else {
                    HimalayaIcon(systemImage, size: 12)
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                }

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
                isHovered ? HimalayaColor.hoverNeutral(isDark) : HimalayaColor.controlSurface(isDark),
                in: shape
            )
            .overlay(
                shape.strokeBorder(
                    isConfirmed ? green.opacity(0.70) : HimalayaColor.borderControl(isDark),
                    lineWidth: 1
                )
            )
            .frame(minHeight: HimalayaHitTarget.minimum)
            .contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .focusEffectDisabled()
        .disabled(isLoading)
        .opacity(1.0) // Anti-flicker rule: never dim sibling or self during fast <150ms probe
        .onHover { isHovered = $0 }
    }
}

// MARK: - Segmented Control (34pt track, 28pt floating card thumb + 3pt padding)

public struct HimalayaSegmentedOption<Value: Hashable & Sendable>: Identifiable {
    public let id: Value
    public let title: String

    public init(_ value: Value, title: String) {
        self.id = value
        self.title = title
    }
}

public struct HimalayaSegmentedControl<Value: Hashable & Sendable>: View {
    public let options: [HimalayaSegmentedOption<Value>]
    @Binding public var selection: Value

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(options: [HimalayaSegmentedOption<Value>], selection: Binding<Value>) {
        self.options = options
        self._selection = selection
    }

    public var body: some View {
        let isDark = colorScheme == .dark
        let trackShape = RoundedRectangle(cornerRadius: HimalayaRadius.control, style: .continuous)
        let thumbShape = RoundedRectangle(cornerRadius: HimalayaRadius.segmentThumb, style: .continuous)

        HStack(spacing: 2) {
            ForEach(options) { option in
                let isSelected = selection == option.id
                Button {
                    guard selection != option.id else { return }
                    HimalayaHaptics.snap()
                    withAnimation(HimalayaMotion.fast(reduceMotion: reduceMotion)) {
                        selection = option.id
                    }
                } label: {
                    Text(option.title)
                        .font(.system(size: 12.5, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(
                            isSelected
                                ? HimalayaColor.textPrimary(isDark)
                                : HimalayaColor.textSecondary(isDark)
                        )
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 11)
                        .frame(height: 28)
                        .background(
                            isSelected ? HimalayaColor.cardSurface(isDark) : Color.clear,
                            in: thumbShape
                        )
                        .overlay(
                            thumbShape.strokeBorder(
                                isSelected ? HimalayaColor.borderSubtle(isDark) : Color.clear,
                                lineWidth: 1
                            )
                        )
                        .shadow(
                            color: isSelected ? Color.black.opacity(isDark ? 0.28 : 0.08) : .clear,
                            radius: 2,
                            x: 0,
                            y: 1
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
            }
        }
        .padding(3)
        .frame(height: HimalayaControlHeight.standard)
        .background(HimalayaColor.segmentedTrack(isDark), in: trackShape)
        .overlay(trackShape.strokeBorder(HimalayaColor.borderSubtle(isDark), lineWidth: 1))
        .frame(minHeight: HimalayaHitTarget.minimum)
        .contentShape(Rectangle())
    }
}

// MARK: - Menu Button (34pt height, .menuStyle(.button) + .menuIndicator(.hidden) to prevent double chevron)

public struct HimalayaMenuButton<MenuContent: View>: View {
    public let title: String
    public let truncationMode: Text.TruncationMode
    private let menuContent: MenuContent

    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovered = false

    public init(
        _ title: String,
        truncationMode: Text.TruncationMode = .tail,
        @ViewBuilder content: () -> MenuContent
    ) {
        self.title = title
        self.truncationMode = truncationMode
        self.menuContent = content()
    }

    public var body: some View {
        let isDark = colorScheme == .dark
        let shape = RoundedRectangle(cornerRadius: HimalayaRadius.control, style: .continuous)

        Menu {
            menuContent
        } label: {
            HStack(spacing: 8) {
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                    .lineLimit(1)
                    .truncationMode(truncationMode)
                Spacer(minLength: 4)
                HimalayaIcon("chevron.up.chevron.down", size: 10.5)
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
            }
            .padding(.horizontal, 11)
            .frame(height: HimalayaControlHeight.standard)
            .background(
                isHovered ? HimalayaColor.hoverNeutral(isDark) : HimalayaColor.controlSurface(isDark),
                in: shape
            )
            .overlay(shape.strokeBorder(HimalayaColor.borderControl(isDark), lineWidth: 1))
            .frame(minHeight: HimalayaHitTarget.minimum)
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .onHover { isHovered = $0 }
    }
}

// MARK: - Input Chrome Modifier (34pt visual height, 44pt invisible hit target)

public struct HimalayaInputChromeModifier: ViewModifier {
    public let isError: Bool
    @Environment(\.colorScheme) private var colorScheme

    public init(isError: Bool = false) {
        self.isError = isError
    }

    public func body(content: Content) -> some View {
        let isDark = colorScheme == .dark
        let shape = RoundedRectangle(cornerRadius: HimalayaRadius.control, style: .continuous)
        let border = isError
            ? HimalayaColor.statusRed(isDark).opacity(0.75)
            : HimalayaColor.borderControl(isDark)

        content
            .textFieldStyle(.plain)
            .font(.system(size: 13, weight: .regular))
            .foregroundStyle(HimalayaColor.textPrimary(isDark))
            .padding(.horizontal, 10)
            .frame(height: HimalayaControlHeight.standard)
            .background(HimalayaColor.inputSurface(isDark), in: shape)
            .overlay(shape.strokeBorder(border, lineWidth: 1))
            .frame(minHeight: HimalayaHitTarget.minimum)
            .contentShape(Rectangle())
            .focusEffectDisabled()
    }
}

extension View {
    public func himalayaInputChrome(isError: Bool = false) -> some View {
        modifier(HimalayaInputChromeModifier(isError: isError))
    }
}

// MARK: - Status Pill (34pt height, Capsule(style: .circular), 168pt reserved width, click-to-probe + 1.2s ✓)

public enum StatusDotTone: Sendable, Equatable {
    case green
    case amber
    case red
    case neutral
}

public struct StatusPill: View {
    public let tone: StatusDotTone
    public let text: String
    public let isLoading: Bool
    public let isConfirmed: Bool
    public let action: (() -> Void)?

    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovered = false

    public init(
        tone: StatusDotTone,
        text: String,
        isLoading: Bool = false,
        isConfirmed: Bool = false,
        action: (() -> Void)? = nil
    ) {
        self.tone = tone
        self.text = text
        self.isLoading = isLoading
        self.isConfirmed = isConfirmed
        self.action = action
    }

    public var body: some View {
        let isDark = colorScheme == .dark
        let shape = Capsule(style: .circular)
        let dotColor: Color = switch tone {
        case .green: HimalayaColor.statusGreen(isDark)
        case .amber: HimalayaColor.statusAmber(isDark)
        case .red: HimalayaColor.statusRed(isDark)
        case .neutral: HimalayaColor.textTertiary(isDark)
        }

        let pillBody = HStack(spacing: 7) {
            if isLoading {
                DelayedLoadingSpinner(isLoading: true)
            } else if isConfirmed {
                HimalayaIcon("checkmark", size: 11)
                    .foregroundStyle(HimalayaColor.statusGreen(isDark))
            } else {
                Circle()
                    .fill(dotColor)
                    .frame(width: 7, height: 7)
            }
            Text(verbatim: text)
                .font(.system(size: 12.5, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(HimalayaColor.textPrimary(isDark))
                .lineLimit(1)
        }
        .padding(.horizontal, 12)
        .frame(minWidth: 168, alignment: .leading)
        .frame(height: HimalayaControlHeight.standard)
        .background(
            isHovered && action != nil ? HimalayaColor.hoverNeutral(isDark) : HimalayaColor.controlSurface(isDark),
            in: shape
        )
        .overlay(
            shape.strokeBorder(
                isConfirmed ? HimalayaColor.statusGreen(isDark).opacity(0.65) : HimalayaColor.borderControl(isDark),
                lineWidth: 1
            )
        )
        .frame(minHeight: HimalayaHitTarget.minimum)
        .contentShape(Rectangle())

        if let action {
            Button {
                HimalayaHaptics.tap()
                action()
            } label: {
                pillBody
            }
            .buttonStyle(HimalayaPressButtonStyle())
            .focusEffectDisabled()
            .onHover { isHovered = $0 }
        } else {
            pillBody
        }
    }
}

// MARK: - Protocol Read-Only Badge (24pt)

public struct ProtocolBadge: View {
    public let label: String
    public let reachable: Bool?

    @Environment(\.colorScheme) private var colorScheme

    public init(_ label: String, reachable: Bool?) {
        self.label = label
        self.reachable = reachable
    }

    public var body: some View {
        let isDark = colorScheme == .dark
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
        .overlay(shape.strokeBorder(HimalayaColor.borderSubtle(isDark), lineWidth: 1))
    }
}

// MARK: - Icon Action Button (34pt visual, 44pt invisible hit target, in-place ✓ confirmation)

public struct HimalayaIconButton: View {
    public let systemImage: String
    public let helpText: String
    public let isConfirmed: Bool
    public let action: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovered = false

    public init(
        systemImage: String,
        helpText: String,
        isConfirmed: Bool = false,
        action: @escaping () -> Void
    ) {
        self.systemImage = systemImage
        self.helpText = helpText
        self.isConfirmed = isConfirmed
        self.action = action
    }

    public var body: some View {
        let isDark = colorScheme == .dark
        let shape = RoundedRectangle(cornerRadius: HimalayaRadius.control, style: .continuous)
        let green = HimalayaColor.statusGreen(isDark)

        Button {
            HimalayaHaptics.tap()
            action()
        } label: {
            Group {
                if isConfirmed {
                    HimalayaIcon("checkmark", size: 12.5)
                        .foregroundStyle(green)
                } else {
                    HimalayaIcon(systemImage, size: 12.5)
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                }
            }
            .frame(width: HimalayaControlHeight.standard, height: HimalayaControlHeight.standard)
            .background(
                isHovered ? HimalayaColor.hoverNeutral(isDark) : HimalayaColor.controlSurface(isDark),
                in: shape
            )
            .overlay(
                shape.strokeBorder(
                    isConfirmed ? green.opacity(0.65) : HimalayaColor.borderControl(isDark),
                    lineWidth: 1
                )
            )
            .frame(minWidth: HimalayaHitTarget.minimum, minHeight: HimalayaHitTarget.minimum)
            .contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .focusEffectDisabled()
        .help(helpText)
        .onHover { isHovered = $0 }
    }
}

// MARK: - List Rows (48pt rowMin guaranteeing 7pt breathing room around 34pt controls)

public struct LabeledRow<Control: View>: View {
    public let label: String
    private let control: Control

    @Environment(\.colorScheme) private var colorScheme

    public init(_ label: String, @ViewBuilder control: () -> Control) {
        self.label = label
        self.control = control()
    }

    public var body: some View {
        let isDark = colorScheme == .dark
        HStack(spacing: 12) {
            Text(label)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(HimalayaColor.textPrimary(isDark))
                .lineLimit(1)
                .layoutPriority(1)
            Spacer(minLength: 8)
            control
        }
        .padding(.horizontal, 4)
        .frame(minHeight: HimalayaControlHeight.rowMin)
    }
}

public struct HimalayaSwitchToggleStyle: ToggleStyle {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init() {}

    public func makeBody(configuration: Configuration) -> some View {
        let isDark = colorScheme == .dark
        let trackFill = configuration.isOn
            ? theme.accent
            : (isDark ? Color.white.opacity(0.16) : Color.black.opacity(0.14))

        Button {
            HimalayaHaptics.snap()
            withAnimation(HimalayaMotion.fast(reduceMotion: reduceMotion)) {
                configuration.isOn.toggle()
            }
        } label: {
            ZStack(alignment: configuration.isOn ? .trailing : .leading) {
                Capsule(style: .circular)
                    .fill(trackFill)
                    .frame(width: 34, height: 20)
                Circle()
                    .fill(Color.white)
                    .frame(width: 16, height: 16)
                    .shadow(color: Color.black.opacity(0.18), radius: 1.5, x: 0, y: 0.75)
                    .padding(2)
            }
            .frame(minWidth: HimalayaHitTarget.minimum, minHeight: HimalayaHitTarget.minimum)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
    }
}

public struct HimalayaToggleRow<Trailing: View>: View {
    public let label: String
    @Binding public var isOn: Bool
    private let trailing: Trailing

    @Environment(\.colorScheme) private var colorScheme

    public init(
        _ label: String,
        isOn: Binding<Bool>,
        @ViewBuilder trailing: () -> Trailing
    ) {
        self.label = label
        self._isOn = isOn
        self.trailing = trailing()
    }

    public var body: some View {
        let isDark = colorScheme == .dark
        HStack(spacing: 10) {
            Text(label)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(HimalayaColor.textPrimary(isDark))
                .lineLimit(1)
                .layoutPriority(1)
            trailing
            Spacer(minLength: 8)
            Toggle("", isOn: $isOn)
                .labelsHidden()
                .toggleStyle(HimalayaSwitchToggleStyle())
        }
        .padding(.horizontal, 4)
        .frame(minHeight: HimalayaControlHeight.rowMin)
    }
}

extension HimalayaToggleRow where Trailing == EmptyView {
    public init(_ label: String, isOn: Binding<Bool>) {
        self.init(label, isOn: isOn) { EmptyView() }
    }
}

public struct HimalayaRowDivider: View {
    @Environment(\.colorScheme) private var colorScheme

    public init() {}

    public var body: some View {
        Rectangle()
            .fill(HimalayaColor.borderSubtle(colorScheme == .dark))
            .frame(height: 1)
            .padding(.horizontal, 4)
    }
}

// MARK: - Reserved Error Slot (fixed height, zero layout jump)

public struct ReservedErrorSlot: View {
    public let message: String?

    @Environment(\.colorScheme) private var colorScheme

    public init(message: String?) {
        self.message = message
    }

    public var body: some View {
        let isDark = colorScheme == .dark
        HStack(spacing: 6) {
            if let message, !message.isEmpty {
                HimalayaIcon("exclamationmark.triangle.fill", size: 11.5)
                    .foregroundStyle(HimalayaColor.statusRed(isDark))
                Text(message)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(HimalayaColor.statusRed(isDark))
                    .lineLimit(2)
            }
            Spacer(minLength: 0)
        }
        .frame(minHeight: 20, alignment: .leading)
        .padding(.horizontal, 4)
        .opacity((message?.isEmpty == false) ? 1 : 0)
    }
}

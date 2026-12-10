public import SwiftUI

// MARK: - List Rows (Strict Single-Baseline 48pt rowMin; Zero Subtitle API)

public struct LabeledRow<Control: View>: View {
    @Environment(\.colorScheme) private var colorScheme

    public let label: String
    public let helpText: String?
    private let control: Control

    public init(_ label: String, helpText: String? = nil, @ViewBuilder control: () -> Control) {
        self.label = label
        self.helpText = helpText
        self.control = control()
    }

    public var body: some View {
        let isDark = colorScheme == .dark
        HStack(spacing: 12) {
            labelView(isDark: isDark)
                .layoutPriority(1)
            Spacer(minLength: 8)
            control
        }
        .padding(.horizontal, 4)
        .frame(minHeight: HimalayaControlHeight.rowMin)
    }

    @ViewBuilder
    private func labelView(isDark: Bool) -> some View {
        let text = Text(label)
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(HimalayaColor.textPrimary(isDark))
            .lineLimit(1)
        if let helpText, !helpText.isEmpty {
            text.help(helpText)
        } else {
            text
        }
    }
}

public struct HimalayaSwitchToggleStyle: ToggleStyle {
    public init() {}

    public func makeBody(configuration: Configuration) -> some View {
        HimalayaSwitchToggleBody(configuration: configuration)
    }
}

private struct HimalayaSwitchToggleBody: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled

    let configuration: ToggleStyleConfiguration

    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    var body: some View {
        let isDark = colorScheme == .dark
        let effectiveHovered = isHovered && isEnabled
        let capsule = Capsule(style: .circular)
        let trackFill: Color = if configuration.isOn {
            theme.accent.opacity(effectiveHovered ? 0.90 : 1.0)
        } else if isDark {
            Color.white.opacity(effectiveHovered ? 0.22 : 0.16)
        } else {
            Color.black.opacity(effectiveHovered ? 0.20 : 0.14)
        }

        Button {
            guard isEnabled else { return }
            HimalayaHaptics.snap()
            withAnimation(HimalayaMotion.press(reduceMotion: reduceMotion)) {
                configuration.isOn.toggle()
            }
        } label: {
            ZStack(alignment: configuration.isOn ? .trailing : .leading) {
                capsule
                    .fill(trackFill)
                    .frame(width: 34, height: 20)
                Circle()
                    .fill(Color.white)
                    .frame(width: 16, height: 16)
                    .shadow(color: Color.black.opacity(0.18), radius: 1.5, x: 0, y: 0.75)
                    .padding(2)
            }
            .overlay(
                HimalayaFocusRing(
                    shape: capsule,
                    isVisible: isKeyboardFocused,
                    isSolidSurface: configuration.isOn
                )
                .allowsHitTesting(false)
            )
            .frame(minWidth: HimalayaHitTarget.minimum, minHeight: HimalayaHitTarget.minimum)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .focused($isFocused)
        .opacity(isEnabled ? 1.0 : HimalayaOpacity.disabled)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: effectiveHovered)
        .onHover { hovering in
            guard isEnabled else {
                isHovered = false
                return
            }
            isHovered = hovering
        }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
        .accessibilityValue(configuration.isOn ? "On" : "Off")
    }
}

public struct HimalayaToggleRow<Trailing: View>: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isEnabled) private var isEnabled

    public let label: String
    public let helpText: String?
    @Binding public var isOn: Bool
    private let trailing: Trailing

    public init(
        _ label: String,
        isOn: Binding<Bool>,
        helpText: String? = nil,
        @ViewBuilder trailing: () -> Trailing
    ) {
        self.label = label
        self.helpText = helpText
        self._isOn = isOn
        self.trailing = trailing()
    }

    public var body: some View {
        let isDark = colorScheme == .dark
        HStack(spacing: 10) {
            labelView(isDark: isDark)
                .layoutPriority(1)
            trailing
            Spacer(minLength: 8)
            Toggle(label, isOn: $isOn)
                .labelsHidden()
                .toggleStyle(HimalayaSwitchToggleStyle())
        }
        .padding(.horizontal, 4)
        .frame(minHeight: HimalayaControlHeight.rowMin)
    }

    @ViewBuilder
    private func labelView(isDark: Bool) -> some View {
        let text = Text(label)
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(HimalayaColor.textPrimary(isDark))
            .opacity(isEnabled ? 1.0 : HimalayaOpacity.disabled)
            .lineLimit(1)
        if let helpText, !helpText.isEmpty {
            text.help(helpText)
        } else {
            text
        }
    }
}

extension HimalayaToggleRow where Trailing == EmptyView {
    public init(_ label: String, isOn: Binding<Bool>, helpText: String? = nil) {
        self.init(label, isOn: isOn, helpText: helpText) { EmptyView() }
    }
}

public struct HimalayaRowDivider: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    public init() {}

    public var body: some View {
        Rectangle()
            .fill(
                HimalayaColor.borderSubtle(
                    colorScheme == .dark,
                    increasedContrast: colorSchemeContrast == .increased
                )
            )
            .frame(height: 1)
            .padding(.horizontal, 4)
    }
}

// MARK: - Input Chrome Modifier (34pt visual height, 44pt invisible hit target, first-responder focus ring)

public struct HimalayaInputChromeModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.isEnabled) private var isEnabled

    public let isError: Bool
    public let isWarning: Bool

    @FocusState private var isFocused: Bool

    public init(isError: Bool = false, isWarning: Bool = false) {
        self.isError = isError
        self.isWarning = isWarning
    }

    public func body(content: Content) -> some View {
        let isDark = colorScheme == .dark
        let increasedContrast = colorSchemeContrast == .increased
        let shape = RoundedRectangle(cornerRadius: HimalayaRadius.control, style: .continuous)
        let border: Color = if isError {
            HimalayaColor.statusRed(isDark).opacity(increasedContrast ? 0.90 : 0.75)
        } else if isWarning {
            HimalayaColor.statusAmber(isDark).opacity(increasedContrast ? 0.90 : 0.75)
        } else {
            HimalayaColor.borderControl(isDark, increasedContrast: increasedContrast)
        }

        content
            .textFieldStyle(.plain)
            .font(.system(size: 13, weight: .regular))
            .foregroundStyle(HimalayaColor.textPrimary(isDark))
            .focused($isFocused)
            .padding(.horizontal, 10)
            .frame(height: HimalayaControlHeight.standard)
            .background(HimalayaColor.inputSurface(isDark), in: shape)
            .overlay(
                ZStack {
                    shape.strokeBorder(border, lineWidth: 1)
                    HimalayaFocusRing(shape: shape, isVisible: isFocused)
                }
                .allowsHitTesting(false)
            )
            .frame(minHeight: HimalayaHitTarget.minimum)
            .contentShape(Rectangle())
            .focusEffectDisabled()
            .opacity(isEnabled ? 1.0 : HimalayaOpacity.disabled)
    }
}

extension View {
    public func himalayaInputChrome(isError: Bool = false, isWarning: Bool = false) -> some View {
        modifier(HimalayaInputChromeModifier(isError: isError, isWarning: isWarning))
    }
}

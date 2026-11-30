public import SwiftUI

// MARK: - List Rows (48pt rowMin guaranteeing 7pt breathing room around 34pt controls)

public struct LabeledRow<Control: View>: View {
    @Environment(\.colorScheme) private var colorScheme

    public let label: String
    private let control: Control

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
    @Environment(\.colorScheme) private var colorScheme

    public let label: String
    @Binding public var isOn: Bool
    private let trailing: Trailing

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

// MARK: - Input Chrome Modifier (34pt visual height, 44pt invisible hit target)

public struct HimalayaInputChromeModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme

    public let isError: Bool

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

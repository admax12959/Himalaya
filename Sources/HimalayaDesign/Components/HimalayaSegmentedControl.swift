public import SwiftUI

// MARK: - Segmented Control (34pt track, 28pt sliding matchedGeometry thumb, 44pt per-segment hit target)

public struct HimalayaSegmentedOption<Value: Hashable & Sendable>: Identifiable, Sendable, Equatable {
    public let id: Value
    public let title: String

    public init(_ value: Value, title: String) {
        self.id = value
        self.title = title
    }
}

public struct HimalayaSegmentedControl<Value: Hashable & Sendable>: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled

    @Namespace private var thumbNamespace

    public let options: [HimalayaSegmentedOption<Value>]
    @Binding public var selection: Value
    public let segmentHorizontalPadding: CGFloat

    public init(
        options: [HimalayaSegmentedOption<Value>],
        selection: Binding<Value>,
        segmentHorizontalPadding: CGFloat = 11
    ) {
        self.options = options
        self._selection = selection
        self.segmentHorizontalPadding = segmentHorizontalPadding
    }

    public var body: some View {
        let isDark = colorScheme == .dark
        let increasedContrast = colorSchemeContrast == .increased
        let selectedValue = selection
        let trackShape = RoundedRectangle(cornerRadius: HimalayaRadius.control, style: .continuous)
        let onSelect = makeSelectAction()
        let namespace = thumbNamespace

        HStack(spacing: 0) {
            ForEach(options) { @Sendable option in
                SegmentOptionButton(
                    option: option,
                    isSelected: selectedValue == option.id,
                    isDark: isDark,
                    horizontalPadding: segmentHorizontalPadding,
                    namespace: namespace,
                    onSelect: onSelect
                )
            }
        }
        .padding(.horizontal, 2)
        .animation(HimalayaMotion.standard(reduceMotion: reduceMotion), value: selectedValue)
        .background {
            trackShape
                .fill(HimalayaColor.segmentedTrack(isDark))
                .frame(height: HimalayaControlHeight.standard)
                .overlay(
                    trackShape.strokeBorder(
                        HimalayaColor.borderSubtle(isDark, increasedContrast: increasedContrast),
                        lineWidth: 1
                    )
                )
                .allowsHitTesting(false)
        }
        .opacity(isEnabled ? 1.0 : HimalayaOpacity.disabled)
    }

    private func makeSelectAction() -> @MainActor @Sendable (Value) -> Void {
        let binding = $selection
        return { @MainActor newValue in
            guard binding.wrappedValue != newValue else { return }
            HimalayaHaptics.snap()
            binding.wrappedValue = newValue
        }
    }
}

private struct SegmentOptionButton<Value: Hashable & Sendable>: View {
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled

    let option: HimalayaSegmentedOption<Value>
    let isSelected: Bool
    let isDark: Bool
    let horizontalPadding: CGFloat
    let namespace: Namespace.ID
    let onSelect: @MainActor @Sendable (Value) -> Void

    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    nonisolated init(
        option: HimalayaSegmentedOption<Value>,
        isSelected: Bool,
        isDark: Bool,
        horizontalPadding: CGFloat,
        namespace: Namespace.ID,
        onSelect: @escaping @MainActor @Sendable (Value) -> Void
    ) {
        self.option = option
        self.isSelected = isSelected
        self.isDark = isDark
        self.horizontalPadding = horizontalPadding
        self.namespace = namespace
        self.onSelect = onSelect
    }

    var body: some View {
        let thumbShape = RoundedRectangle(cornerRadius: HimalayaRadius.segmentThumb, style: .continuous)
        let increasedContrast = colorSchemeContrast == .increased
        let effectiveHovered = isHovered && isEnabled && !isSelected

        Button(action: triggerSelection) {
            Text(option.title)
                .font(.system(size: 12.5, weight: isSelected ? .semibold : .medium))
                .foregroundStyle(
                    (isSelected || effectiveHovered)
                        ? HimalayaColor.textPrimary(isDark)
                        : HimalayaColor.textSecondary(isDark)
                )
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, horizontalPadding)
                .frame(height: 28)
                .background(
                    SegmentThumbBackground(
                        isSelected: isSelected,
                        isHovered: effectiveHovered,
                        isDark: isDark,
                        increasedContrast: increasedContrast,
                        thumbShape: thumbShape,
                        namespace: namespace
                    )
                )
                .overlay(
                    HimalayaFocusRing(shape: thumbShape, isVisible: isKeyboardFocused)
                        .allowsHitTesting(false)
                )
                .padding(.horizontal, 1)
                .frame(minHeight: HimalayaHitTarget.minimum)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .focused($isFocused)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: effectiveHovered)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .onHover { hovering in
            guard isEnabled && !isSelected else {
                isHovered = false
                return
            }
            isHovered = hovering
        }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }

    private func triggerSelection() {
        guard isEnabled else { return }
        onSelect(option.id)
    }
}

private struct SegmentThumbBackground: View {
    let isSelected: Bool
    let isHovered: Bool
    let isDark: Bool
    let increasedContrast: Bool
    let thumbShape: RoundedRectangle
    let namespace: Namespace.ID

    var body: some View {
        ZStack {
            if isHovered && !isSelected {
                thumbShape
                    .fill(HimalayaColor.hoverNeutral(isDark))
            }
            if isSelected {
                thumbShape
                    .fill(HimalayaColor.cardSurface(isDark))
                    .overlay(
                        thumbShape.strokeBorder(
                            HimalayaColor.borderSubtle(isDark, increasedContrast: increasedContrast),
                            lineWidth: 1
                        )
                        .allowsHitTesting(false)
                    )
                    .shadow(
                        color: Color.black.opacity(isDark ? 0.28 : 0.08),
                        radius: 2,
                        x: 0,
                        y: 1
                    )
                    .matchedGeometryEffect(id: "himalayaSegmentThumb", in: namespace)
            }
        }
    }
}

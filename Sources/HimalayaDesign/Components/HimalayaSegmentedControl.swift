public import SwiftUI

// MARK: - Segmented Control (34pt track, 28pt floating card thumb + 3pt padding, 44pt per-segment hit target)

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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public let options: [HimalayaSegmentedOption<Value>]
    @Binding public var selection: Value

    public init(options: [HimalayaSegmentedOption<Value>], selection: Binding<Value>) {
        self.options = options
        self._selection = selection
    }

    public var body: some View {
        let isDark = colorScheme == .dark
        let selectedValue = selection
        let trackShape = RoundedRectangle(cornerRadius: HimalayaRadius.control, style: .continuous)
        let onSelect = makeSelectAction()

        HStack(spacing: 0) {
            ForEach(options) { @Sendable option in
                SegmentOptionButton(
                    option: option,
                    isSelected: selectedValue == option.id,
                    isDark: isDark,
                    onSelect: onSelect
                )
            }
        }
        .padding(.horizontal, 2)
        .background {
            trackShape
                .fill(HimalayaColor.segmentedTrack(isDark))
                .frame(height: HimalayaControlHeight.standard)
                .overlay(
                    trackShape.strokeBorder(HimalayaColor.borderSubtle(isDark), lineWidth: 1)
                )
                .allowsHitTesting(false)
        }
    }

    private func makeSelectAction() -> @MainActor @Sendable (Value) -> Void {
        let binding = $selection
        let reduce = reduceMotion
        return { @MainActor newValue in
            guard binding.wrappedValue != newValue else { return }
            HimalayaHaptics.snap()
            withAnimation(HimalayaMotion.fast(reduceMotion: reduce)) {
                binding.wrappedValue = newValue
            }
        }
    }
}

private struct SegmentOptionButton<Value: Hashable & Sendable>: View {
    let option: HimalayaSegmentedOption<Value>
    let isSelected: Bool
    let isDark: Bool
    let onSelect: @MainActor @Sendable (Value) -> Void

    nonisolated init(
        option: HimalayaSegmentedOption<Value>,
        isSelected: Bool,
        isDark: Bool,
        onSelect: @escaping @MainActor @Sendable (Value) -> Void
    ) {
        self.option = option
        self.isSelected = isSelected
        self.isDark = isDark
        self.onSelect = onSelect
    }

    var body: some View {
        let thumbShape = RoundedRectangle(cornerRadius: HimalayaRadius.segmentThumb, style: .continuous)

        Button(action: triggerSelection) {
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
                .padding(.horizontal, 1)
                .frame(minHeight: HimalayaHitTarget.minimum)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func triggerSelection() {
        onSelect(option.id)
    }
}

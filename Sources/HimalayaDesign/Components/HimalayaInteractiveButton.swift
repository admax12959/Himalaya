public import SwiftUI

// MARK: - Interactive Button Haptic Feedback

public enum HimalayaButtonHaptic: Equatable, Sendable {
    case none
    case tap
    case snap

    @MainActor
    public func trigger() {
        switch self {
        case .none:
            break
        case .tap:
            HimalayaHaptics.tap()
        case .snap:
            HimalayaHaptics.snap()
        }
    }
}

// MARK: - Explicit Hover & Keyboard Focus Phases

private enum InteractiveHoverPhase: Equatable, Sendable {
    case idle
    case hovered

    var isHovered: Bool { self == .hovered }
}

private enum InteractiveFocusPhase: Equatable, Sendable {
    case idle
    case keyboard

    var isKeyboard: Bool { self == .keyboard }
}

// MARK: - Shared Focus-Ring + Hover + Press Interactive Button Primitive

public struct HimalayaInteractiveButton<S: InsettableShape, Label: View>: View {
    public let shape: S
    public let visualHeight: CGFloat?
    public let minHitHeight: CGFloat?
    public let horizontalPadding: CGFloat
    public let verticalPadding: CGFloat
    public let fillWidth: Bool
    public let alignment: Alignment
    public let haptic: HimalayaButtonHaptic
    public let isSelected: Bool
    public let isDisabled: Bool
    public let borderWidth: CGFloat
    public let isSolidSurface: Bool

    private let backgroundFill: @MainActor @Sendable (Bool) -> Color
    private let borderStroke: @MainActor @Sendable (Bool) -> Color?
    private let onFocusChanged: (@MainActor @Sendable (Bool) -> Void)?
    private let action: @MainActor @Sendable () -> Void
    private let label: @MainActor @Sendable (Bool) -> Label

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled
    @State private var hoverPhase: InteractiveHoverPhase = .idle
    @State private var focusPhase: InteractiveFocusPhase = .idle
    @FocusState private var isFocused: Bool

    public nonisolated init(
        shape: S,
        visualHeight: CGFloat? = nil,
        minHitHeight: CGFloat? = nil,
        horizontalPadding: CGFloat = 0,
        verticalPadding: CGFloat = 0,
        fillWidth: Bool = false,
        alignment: Alignment = .leading,
        haptic: HimalayaButtonHaptic = .tap,
        isSelected: Bool = false,
        isDisabled: Bool = false,
        borderWidth: CGFloat = 1,
        isSolidSurface: Bool = false,
        background: @escaping @MainActor @Sendable (Bool) -> Color = { _ in .clear },
        border: @escaping @MainActor @Sendable (Bool) -> Color? = { _ in nil },
        onFocusChanged: (@MainActor @Sendable (Bool) -> Void)? = nil,
        action: @escaping @MainActor @Sendable () -> Void,
        @ViewBuilder label: @escaping @MainActor @Sendable (Bool) -> Label
    ) {
        self.shape = shape
        self.visualHeight = visualHeight
        self.minHitHeight = minHitHeight
        self.horizontalPadding = horizontalPadding
        self.verticalPadding = verticalPadding
        self.fillWidth = fillWidth
        self.alignment = alignment
        self.haptic = haptic
        self.isSelected = isSelected
        self.isDisabled = isDisabled
        self.borderWidth = borderWidth
        self.isSolidSurface = isSolidSurface
        self.backgroundFill = background
        self.borderStroke = border
        self.onFocusChanged = onFocusChanged
        self.action = action
        self.label = label
    }

    public var body: some View {
        let effectiveDisabled = isDisabled || !isEnabled
        let effectiveHovered = hoverPhase.isHovered && !effectiveDisabled
        let effectiveFocusVisible = focusPhase.isKeyboard && !effectiveDisabled
        let border = borderStroke(effectiveHovered)

        Button {
            guard !effectiveDisabled else { return }
            haptic.trigger()
            action()
        } label: {
            label(effectiveHovered)
                .padding(.horizontal, horizontalPadding)
                .padding(.vertical, verticalPadding)
                .frame(maxWidth: fillWidth ? .infinity : nil, alignment: alignment)
                .frame(height: visualHeight)
                .background(backgroundFill(effectiveHovered), in: shape)
                .overlay(
                    ZStack {
                        if let border, borderWidth.isFinite, borderWidth > 0 {
                            shape.strokeBorder(border, lineWidth: borderWidth)
                        }
                        HimalayaFocusRing(
                            shape: shape,
                            isVisible: effectiveFocusVisible,
                            isSolidSurface: isSolidSurface
                        )
                    }
                )
                .frame(minHeight: minHitHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .focusEffectDisabled()
        .focused($isFocused)
        .disabled(isDisabled)
        .opacity(isDisabled ? HimalayaOpacity.disabled : 1.0)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: effectiveHovered)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isSelected)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .onHover { hovering in
            hoverPhase = (!effectiveDisabled && hovering) ? .hovered : .idle
        }
        .onChange(of: isDisabled) { _, disabled in
            if disabled {
                hoverPhase = .idle
                focusPhase = .idle
            }
        }
        .onChange(of: isFocused) { _, focused in
            let activeFocus = focused && !effectiveDisabled
            focusPhase = (activeFocus && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()) ? .keyboard : .idle
            onFocusChanged?(activeFocus)
        }
    }
}

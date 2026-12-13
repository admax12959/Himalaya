import HimalayaCore
import HimalayaDesign
import SwiftUI

// MARK: - Keyboard Focus Ring Modifier

private struct ComputeKeyboardFocusRingModifier<S: InsettableShape>: ViewModifier {
    let shape: S
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    func body(content: Content) -> some View {
        content
            .overlay(HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused).allowsHitTesting(false))
            .focusEffectDisabled()
            .focused($isFocused)
            .onChange(of: isFocused) { _, focused in
                isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
            }
    }
}

extension View {
    func himalayaKeyboardFocusRing<S: InsettableShape>(shape: S) -> some View {
        modifier(ComputeKeyboardFocusRingModifier(shape: shape))
    }
}

// MARK: - DisplayLink-Safe Selectable Row (Unified Across Popovers, Hot-Swap, Config & Recent Runs)

struct ComputeSelectableRow<Label: View, Trailing: View>: View {
    let isSelected: Bool
    let isDark: Bool
    let cornerRadius: CGFloat
    let minHeight: CGFloat
    let leadingPadding: CGFloat
    let trailingPadding: CGFloat
    let verticalPadding: CGFloat
    let selectedFill: Color?
    let hoverFill: Color?
    let borderColor: Color?
    let opacity: Double
    let usePressStyle: Bool
    let accessibilityText: String?
    let onSelect: @MainActor @Sendable () -> Void
    let label: @MainActor @Sendable () -> Label
    let trailing: @MainActor @Sendable () -> Trailing

    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    nonisolated init(
        isSelected: Bool, isDark: Bool, cornerRadius: CGFloat = 7, minHeight: CGFloat = 34,
        leadingPadding: CGFloat = 8, trailingPadding: CGFloat = 8, verticalPadding: CGFloat = 0,
        selectedFill: Color? = nil, hoverFill: Color? = nil, borderColor: Color? = nil,
        opacity: Double = 1.0, usePressStyle: Bool = false, accessibilityText: String? = nil,
        onSelect: @escaping @MainActor @Sendable () -> Void,
        @ViewBuilder label: @escaping @MainActor @Sendable () -> Label,
        @ViewBuilder trailing: @escaping @MainActor @Sendable () -> Trailing
    ) {
        self.isSelected = isSelected; self.isDark = isDark; self.cornerRadius = cornerRadius
        self.minHeight = minHeight; self.leadingPadding = leadingPadding; self.trailingPadding = trailingPadding
        self.verticalPadding = verticalPadding; self.selectedFill = selectedFill; self.hoverFill = hoverFill
        self.borderColor = borderColor; self.opacity = opacity; self.usePressStyle = usePressStyle
        self.accessibilityText = accessibilityText; self.onSelect = onSelect
        self.label = label; self.trailing = trailing
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let bg: Color = isSelected
            ? (selectedFill ?? HimalayaColor.selectedNeutral(isDark))
            : (isHovered ? (hoverFill ?? HimalayaColor.hoverNeutral(isDark)) : .clear)

        HStack(spacing: 4) {
            rowButton
            trailing()
        }
        .padding(.trailing, Trailing.self == EmptyView.self ? 0 : 4)
        .background(bg, in: shape)
        .overlay(shape.strokeBorder(borderColor ?? .clear, lineWidth: borderColor == nil ? 0 : 1).allowsHitTesting(false))
        .overlay(HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused).allowsHitTesting(false))
        .opacity(opacity)
        .onHover { isHovered = $0 }
    }

    @ViewBuilder
    private var rowButton: some View {
        let base = Button(action: onSelect) {
            label()
                .padding(.leading, leadingPadding).padding(.trailing, trailingPadding).padding(.vertical, verticalPadding)
                .frame(maxWidth: .infinity, minHeight: minHeight, alignment: .leading)
                .contentShape(Rectangle())
        }
        .focusEffectDisabled()
        .focused($isFocused)
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }

        if let accessibilityText {
            if usePressStyle {
                base.buttonStyle(HimalayaPressButtonStyle()).accessibilityLabel(accessibilityText)
            } else {
                base.buttonStyle(.plain).accessibilityLabel(accessibilityText)
            }
        } else if usePressStyle {
            base.buttonStyle(HimalayaPressButtonStyle())
        } else {
            base.buttonStyle(.plain)
        }
    }
}

extension ComputeSelectableRow where Trailing == EmptyView {
    nonisolated init(
        isSelected: Bool, isDark: Bool, cornerRadius: CGFloat = 7, minHeight: CGFloat = 34,
        leadingPadding: CGFloat = 8, trailingPadding: CGFloat = 8, verticalPadding: CGFloat = 0,
        selectedFill: Color? = nil, hoverFill: Color? = nil, borderColor: Color? = nil,
        opacity: Double = 1.0, usePressStyle: Bool = false, accessibilityText: String? = nil,
        onSelect: @escaping @MainActor @Sendable () -> Void,
        @ViewBuilder label: @escaping @MainActor @Sendable () -> Label
    ) {
        self.init(
            isSelected: isSelected, isDark: isDark, cornerRadius: cornerRadius, minHeight: minHeight,
            leadingPadding: leadingPadding, trailingPadding: trailingPadding, verticalPadding: verticalPadding,
            selectedFill: selectedFill, hoverFill: hoverFill, borderColor: borderColor, opacity: opacity,
            usePressStyle: usePressStyle, accessibilityText: accessibilityText, onSelect: onSelect,
            label: label, trailing: { EmptyView() }
        )
    }
}

// MARK: - Adaptive Compact / Regular Stack (Eliminates 16+ Compact Branches)

struct ComputeAdaptiveStack<Leading: View, Trailing: View>: View {
    let isCompact: Bool
    let compactSpacing: CGFloat
    let regularSpacing: CGFloat
    let horizontalAlignment: VerticalAlignment
    let spacerMinLength: CGFloat
    let leading: Leading
    let trailing: Trailing

    init(
        isCompact: Bool, compactSpacing: CGFloat = 8, regularSpacing: CGFloat = 10,
        alignment: VerticalAlignment = .center, spacerMinLength: CGFloat = 8,
        @ViewBuilder leading: () -> Leading, @ViewBuilder trailing: () -> Trailing
    ) {
        self.isCompact = isCompact; self.compactSpacing = compactSpacing; self.regularSpacing = regularSpacing
        self.horizontalAlignment = alignment; self.spacerMinLength = spacerMinLength
        self.leading = leading(); self.trailing = trailing()
    }

    var body: some View {
        if isCompact {
            VStack(alignment: .leading, spacing: compactSpacing) { leading; trailing }
        } else {
            HStack(alignment: horizontalAlignment, spacing: regularSpacing) { leading; Spacer(minLength: spacerMinLength); trailing }
        }
    }
}

// MARK: - Isolated Popover Trigger (P2 Isolation + CE #14 Global Mutex + 180ms Coyote Time)

struct ComputeTokenPopoverTrigger<Label: View>: View {
    let token: ComputePopoverToken
    let arrowEdge: Edge
    @Bindable var viewModel: ComputeViewModel
    let l10n: L10n
    let label: (_ isHovered: Bool, _ isActive: Bool, _ open: @escaping () -> Void) -> Label

    @State private var isHovered = false
    @State private var isPopoverShown = false
    @State private var isClickOpened = false

    init(
        token: ComputePopoverToken, arrowEdge: Edge = .bottom, viewModel: ComputeViewModel, l10n: L10n,
        @ViewBuilder label: @escaping (_ isHovered: Bool, _ isActive: Bool, _ open: @escaping () -> Void) -> Label
    ) {
        self.token = token; self.arrowEdge = arrowEdge; self.viewModel = viewModel; self.l10n = l10n; self.label = label
    }

    private var isActive: Bool { viewModel.activePopoverToken == token }

    var body: some View {
        label(isHovered, isActive) {
            HimalayaHaptics.tap()
            isClickOpened = true
            viewModel.sendUXEvent(.openPopover(token))
        }
        .onHover { hovering in
            isHovered = hovering
            guard isActive else { return }
            if hovering { viewModel.sendUXEvent(.pointerEnteredPopoverOrAnchor(token)) }
            else if !isClickOpened { viewModel.sendUXEvent(.pointerLeftPopoverAndAnchor) }
        }
        .popover(isPresented: $isPopoverShown, arrowEdge: arrowEdge) {
            ComputeTokenPopoverRouter(token: token, viewModel: viewModel, l10n: l10n)
                .onHover { hovering in
                    if hovering { viewModel.sendUXEvent(.pointerEnteredPopoverOrAnchor(token)) }
                    else if !isClickOpened { viewModel.sendUXEvent(.pointerLeftPopoverAndAnchor) }
                }
        }
        .onAppear {
            if isActive && !isPopoverShown {
                isClickOpened = true
                isPopoverShown = true
            }
        }
        .onDisappear {
            if isPopoverShown { isPopoverShown = false }
        }
        .onChange(of: isActive) { _, active in
            if active { isClickOpened = true }
            if isPopoverShown != active { isPopoverShown = active }
        }
        .onChange(of: isPopoverShown) { _, shown in
            if !shown {
                isClickOpened = false
                if isActive { viewModel.sendUXEvent(.closePopover) }
            }
        }
    }
}

// MARK: - Unified Popover Chrome, Progress Track, Tinted Callout & Small Atoms

struct ComputePopoverContainer<Content: View>: View {
    let width: CGFloat; let padding: CGFloat; let spacing: CGFloat; let content: Content

    init(width: CGFloat = 280, padding: CGFloat = 10, spacing: CGFloat = 6, @ViewBuilder content: () -> Content) {
        self.width = width; self.padding = padding; self.spacing = spacing; self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: spacing) { content }.padding(padding).frame(width: width)
    }
}

struct ComputePopoverHeader: View {
    let title: String; let isDark: Bool; let helpText: String?
    let helpToken: ComputePopoverToken?; let viewModel: ComputeViewModel?

    init(_ title: String, isDark: Bool, helpText: String? = nil, helpToken: ComputePopoverToken? = nil, viewModel: ComputeViewModel? = nil) {
        self.title = title; self.isDark = isDark; self.helpText = helpText; self.helpToken = helpToken; self.viewModel = viewModel
    }

    var body: some View {
        HStack {
            Text(title).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(HimalayaColor.textTertiary(isDark))
            Spacer()
            if let helpText {
                HimalayaHelpPopoverTrigger(accessibilityLabel: title, helpText: title, arrowEdge: .trailing) {
                    Text(helpText).font(.system(size: 12)).foregroundStyle(HimalayaColor.textSecondary(isDark))
                        .fixedSize(horizontal: false, vertical: true).frame(width: 240, alignment: .leading).padding(12)
                        .onHover { hovering in
                            if hovering, let helpToken { viewModel?.sendUXEvent(.pointerEnteredPopoverOrAnchor(helpToken)) }
                        }
                }
            }
        }
        .padding(.horizontal, 6)
    }
}

struct ComputeProgressTrack: View, Equatable {
    let fraction: Double; let fillColor: Color; let isDark: Bool; let height: CGFloat; let reduceMotion: Bool
    @Environment(\.accessibilityReduceMotion) private var envReduceMotion

    nonisolated init(fraction: Double, fillColor: Color, isDark: Bool, height: CGFloat = 2, reduceMotion: Bool) {
        self.fraction = fraction; self.fillColor = fillColor; self.isDark = isDark; self.height = height; self.reduceMotion = reduceMotion
    }

    nonisolated static func == (lhs: ComputeProgressTrack, rhs: ComputeProgressTrack) -> Bool {
        lhs.fraction == rhs.fraction && lhs.fillColor == rhs.fillColor && lhs.isDark == rhs.isDark
            && lhs.height == rhs.height && lhs.reduceMotion == rhs.reduceMotion
    }

    var body: some View {
        let effectiveReduceMotion = reduceMotion || envReduceMotion
        ZStack(alignment: .leading) {
            Capsule().fill(HimalayaColor.segmentedTrack(isDark)).frame(height: height)
            Capsule().fill(fillColor).frame(height: height)
                .scaleEffect(x: max(0.03, min(1.0, fraction)), y: 1.0, anchor: .leading)
                .animation(HimalayaMotion.standard(reduceMotion: effectiveReduceMotion), value: fraction)
        }
    }
}

struct ComputeTintedCallout<Content: View>: View {
    let tint: Color; let isDark: Bool; let horizontalPadding: CGFloat; let verticalPadding: CGFloat
    let fillOpacityDark: Double; let fillOpacityLight: Double; let borderOpacity: Double; let content: Content

    init(
        tint: Color, isDark: Bool, horizontalPadding: CGFloat = 14, verticalPadding: CGFloat = 12,
        fillOpacityDark: Double = 0.12, fillOpacityLight: Double = 0.08, borderOpacity: Double = 0.28,
        @ViewBuilder content: () -> Content
    ) {
        self.tint = tint; self.isDark = isDark; self.horizontalPadding = horizontalPadding; self.verticalPadding = verticalPadding
        self.fillOpacityDark = fillOpacityDark; self.fillOpacityLight = fillOpacityLight; self.borderOpacity = borderOpacity
        self.content = content()
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        content
            .padding(.horizontal, horizontalPadding).padding(.vertical, verticalPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(tint.opacity(isDark ? fillOpacityDark : fillOpacityLight), in: shape)
            .overlay(shape.strokeBorder(tint.opacity(borderOpacity), lineWidth: 1).allowsHitTesting(false))
    }
}

struct ComputeRowMiniIconButton: View {
    let systemImage: String; let helpText: String; let tint: Color; let isDark: Bool
    let action: @MainActor @Sendable () -> Void
    @State private var isHovered = false

    nonisolated init(systemImage: String, helpText: String, tint: Color, isDark: Bool, action: @escaping @MainActor @Sendable () -> Void) {
        self.systemImage = systemImage; self.helpText = helpText; self.tint = tint; self.isDark = isDark; self.action = action
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        Button(action: action) {
            HimalayaIcon(systemImage, size: 12).foregroundStyle(tint).frame(width: 24, height: 24)
                .background(isHovered ? HimalayaColor.hoverNeutral(isDark) : Color.clear, in: shape)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain).himalayaKeyboardFocusRing(shape: shape)
        .help(helpText).accessibilityLabel(helpText).onHover { isHovered = $0 }
    }
}

struct ComputeQuantizationSegmentedControl: View {
    @Binding var selection: QuantizationPreset
    let l10n: L10n; let isDisabled: Bool

    var body: some View {
        HimalayaSegmentedControl(
            options: [
                HimalayaSegmentedOption(.auto, title: l10n.computePopQuantAuto),
                HimalayaSegmentedOption(.q8_0, title: "Q8_0"),
                HimalayaSegmentedOption(.q6_K, title: "Q6_K"),
                HimalayaSegmentedOption(.q4_K_M, title: "Q4_K_M")
            ],
            selection: $selection
        )
        .disabled(isDisabled)
    }
}

struct ComputeContextLengthSegmentedControl: View {
    @Binding var selection: ComputeContextLengthOption
    let l10n: L10n; let isDisabled: Bool; var compact: Bool = false

    var body: some View {
        HimalayaSegmentedControl(
            options: [
                HimalayaSegmentedOption(.auto, title: l10n.computeContextLengthAuto),
                HimalayaSegmentedOption(.k32, title: "32K"),
                HimalayaSegmentedOption(.k64, title: "64K"),
                HimalayaSegmentedOption(.k128, title: "128K"),
                HimalayaSegmentedOption(.k256, title: "256K"),
                HimalayaSegmentedOption(.k512, title: "512K"),
                HimalayaSegmentedOption(.m1, title: "1M")
            ],
            selection: $selection,
            segmentHorizontalPadding: compact ? 4.5 : 8,
            fontSize: compact ? 11.5 : 12.5
        )
        .disabled(isDisabled)
        .accessibilityLabel(l10n.computeContextLengthLabel)
    }
}

struct ComputeStatusPill: View {
    let text: String; let tint: Color; let isDark: Bool

    var body: some View {
        let pillShape = Capsule()
        HStack(spacing: 5) {
            Circle().fill(tint).frame(width: 6, height: 6).accessibilityHidden(true)
            Text(text).font(.system(size: 11.5, weight: .semibold)).monospacedDigit().foregroundStyle(tint).lineLimit(1)
        }
        .fixedSize(horizontal: true, vertical: false).padding(.horizontal, 8).padding(.vertical, 3)
        .background(tint.opacity(isDark ? 0.14 : 0.10), in: pillShape)
        .overlay(pillShape.strokeBorder(tint.opacity(0.28), lineWidth: 1).allowsHitTesting(false))
    }
}

struct ComputeDiagnosticCopyButton: View {
    let viewModel: ComputeViewModel; let l10n: L10n

    var body: some View {
        HimalayaSecondaryButton(
            viewModel.isDiagnosticBundleCopied ? l10n.computeDiagnosticBundleCopiedShort : l10n.computeCopyDiagnosticBundleAction,
            systemImage: "doc.on.clipboard", isConfirmed: viewModel.isDiagnosticBundleCopied
        ) { viewModel.copyDiagnosticBundle(l10n: l10n) }
    }
}

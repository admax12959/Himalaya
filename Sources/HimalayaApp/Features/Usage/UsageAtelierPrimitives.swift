import Foundation
import HimalayaCore
import HimalayaDesign
import SwiftUI

// MARK: - Explicit Interactive Hover & Keyboard Focus Phases (Zero Loose Booleans)

internal enum UsageHoverPhase: Equatable, Sendable {
    case idle, hovered
    var isHovered: Bool { self == .hovered }
}

internal enum UsageFocusPhase: Equatable, Sendable {
    case idle, keyboard
    var isKeyboard: Bool { self == .keyboard }
}

internal enum UsageButtonHaptic: Equatable, Sendable {
    case none, tap, snap
    @MainActor func trigger() {
        switch self { case .none: break; case .tap: HimalayaHaptics.tap(); case .snap: HimalayaHaptics.snap() }
    }
}

// MARK: - Shared 120ms Coyote-Time Leaf Hover Controller (`UsageScatterInteractionMachine`)

@MainActor
@Observable
internal final class UsageCoyoteHoverController {
    private(set) var machine = UsageScatterInteractionMachine()
    @ObservationIgnored private var graceTask: Task<Void, Never>?

    var activePointID: String? { machine.activePointID }
    var hoveredPointID: String? { machine.hoveredPointID }
    var selectedPointID: String? { machine.selectedPointID }

    func send(
        _ event: UsageScatterInteractionMachine.Event,
        graceMs: Int = UsageScatterInteractionMachine.coyoteGraceMs,
        onOpen: (@MainActor (String) -> Void)? = nil
    ) {
        for effect in machine.transition(event) {
            switch effect {
            case .none: break
            case .cancelGraceTimer: graceTask?.cancel(); graceTask = nil
            case .scheduleGraceTimer(let generation):
                graceTask?.cancel()
                graceTask = Task { @MainActor [weak self] in
                    do { try await Task.sleep(for: .milliseconds(graceMs)) } catch { return }
                    guard !Task.isCancelled, let self else { return }
                    self.send(.graceTimerFired(generation: generation), graceMs: graceMs, onOpen: onOpen)
                }
            case .openTarget(let pointID): onOpen?(pointID)
            }
        }
    }

    func reset() { graceTask?.cancel(); graceTask = nil; _ = machine.transition(.reset) }
}

// MARK: - Shared Focus-Ring + Hover + Press Interactive Button Primitive

internal struct UsageAtelierInteractiveButton<S: InsettableShape, Label: View>: View {
    let shape: S; let visualHeight: CGFloat?; let minHitHeight: CGFloat?
    let horizontalPadding: CGFloat; let verticalPadding: CGFloat; let fillWidth: Bool
    let haptic: UsageButtonHaptic; let isSelected: Bool
    let backgroundFill: @MainActor @Sendable (Bool) -> Color
    let borderStroke: @MainActor @Sendable (Bool) -> Color?
    let action: @MainActor @Sendable () -> Void
    let label: @MainActor @Sendable (Bool) -> Label

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hoverPhase: UsageHoverPhase = .idle
    @State private var focusPhase: UsageFocusPhase = .idle
    @FocusState private var isFocused: Bool

    nonisolated init(
        shape: S, visualHeight: CGFloat? = nil, minHitHeight: CGFloat? = nil,
        horizontalPadding: CGFloat = 0, verticalPadding: CGFloat = 0, fillWidth: Bool = false,
        haptic: UsageButtonHaptic = .tap, isSelected: Bool = false,
        background: @escaping @MainActor @Sendable (Bool) -> Color,
        border: @escaping @MainActor @Sendable (Bool) -> Color? = { _ in nil },
        action: @escaping @MainActor @Sendable () -> Void,
        @ViewBuilder label: @escaping @MainActor @Sendable (Bool) -> Label
    ) {
        self.shape = shape; self.visualHeight = visualHeight; self.minHitHeight = minHitHeight
        self.horizontalPadding = horizontalPadding; self.verticalPadding = verticalPadding
        self.fillWidth = fillWidth; self.haptic = haptic; self.isSelected = isSelected
        self.backgroundFill = background; self.borderStroke = border; self.action = action; self.label = label
    }

    var body: some View {
        let hovered = hoverPhase.isHovered
        let border = borderStroke(hovered)
        Button { haptic.trigger(); action() } label: {
            label(hovered)
                .padding(.horizontal, horizontalPadding).padding(.vertical, verticalPadding)
                .frame(maxWidth: fillWidth ? .infinity : nil, alignment: .leading)
                .frame(height: visualHeight)
                .background(backgroundFill(hovered), in: shape)
                .overlay(
                    ZStack {
                        if let border { shape.strokeBorder(border, lineWidth: 1) }
                        HimalayaFocusRing(shape: shape, isVisible: focusPhase.isKeyboard)
                    }
                )
                .frame(minHeight: minHitHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .focusEffectDisabled()
        .focused($isFocused)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: hoverPhase)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isSelected)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .onHover { hoverPhase = $0 ? .hovered : .idle }
        .onChange(of: isFocused) { _, focused in
            focusPhase = (focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()) ? .keyboard : .idle
        }
    }
}

// MARK: - Shared Compact Segmented Bar (`@Sendable ForEach` + DisplayLink-Safe)

internal struct UsageCompactSegmentOption<Value: Hashable & Sendable>: Identifiable, Sendable, Equatable {
    let value: Value; let title: String; let helpText: String?
    var id: Value { value }
    nonisolated init(_ value: Value, title: String, helpText: String? = nil) {
        self.value = value; self.title = title; self.helpText = helpText
    }
}

internal struct UsageCompactSegmentedBar<Value: Hashable & Sendable>: View {
    let options: [UsageCompactSegmentOption<Value>]; let selection: Value; let isDark: Bool
    let itemHeight: CGFloat; let minHitHeight: CGFloat; let horizontalPadding: CGFloat
    let onSelect: @MainActor @Sendable (Value) -> Void

    nonisolated init(
        options: [UsageCompactSegmentOption<Value>], selection: Value, isDark: Bool,
        itemHeight: CGFloat = 24, minHitHeight: CGFloat = 30, horizontalPadding: CGFloat = 9,
        onSelect: @escaping @MainActor @Sendable (Value) -> Void
    ) {
        self.options = options; self.selection = selection; self.isDark = isDark
        self.itemHeight = itemHeight; self.minHitHeight = minHitHeight
        self.horizontalPadding = horizontalPadding; self.onSelect = onSelect
    }

    var body: some View {
        let trackShape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        let pillShape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        let currentSelection = selection, dark = isDark, selectAction = onSelect
        let height = itemHeight, hitHeight = minHitHeight, padX = horizontalPadding

        HStack(spacing: 2) {
            ForEach(options) { @Sendable option in
                let isActive = option.value == currentSelection
                UsageAtelierInteractiveButton(
                    shape: pillShape, visualHeight: height, minHitHeight: hitHeight,
                    horizontalPadding: padX, haptic: .snap, isSelected: isActive,
                    background: { isActive ? HimalayaColor.cardSurface(dark) : ($0 ? HimalayaColor.hoverNeutral(dark) : .clear) },
                    action: { selectAction(option.value) }
                ) { _ in
                    Text(verbatim: option.title)
                        .font(.system(size: 11.5, weight: isActive ? .semibold : .medium))
                        .foregroundStyle(isActive ? HimalayaColor.textPrimary(dark) : HimalayaColor.textSecondary(dark))
                        .lineLimit(1).fixedSize(horizontal: true, vertical: false)
                }
                .help(option.helpText ?? "")
                .accessibilityLabel(option.title)
            }
        }
        .padding(2)
        .background(HimalayaColor.segmentedTrack(isDark), in: trackShape)
        .overlay(trackShape.strokeBorder(HimalayaColor.borderSubtle(isDark), lineWidth: 1))
    }
}

// MARK: - Shared 4x1 / 2x2 Responsive Grid, Detail KPI Tile & Width Observer

internal struct UsageResponsiveQuadGrid<Item, Content: View>: View {
    let items: [Item]; let isFourColumns: Bool
    let wideSpacing: CGFloat; let narrowColumnSpacing: CGFloat; let narrowRowSpacing: CGFloat
    let alignment: VerticalAlignment; let content: (Int, Item) -> Content

    init(
        items: [Item], isFourColumns: Bool, wideSpacing: CGFloat = 12,
        narrowColumnSpacing: CGFloat = 12, narrowRowSpacing: CGFloat = 10,
        alignment: VerticalAlignment = .top, @ViewBuilder content: @escaping (Int, Item) -> Content
    ) {
        self.items = items; self.isFourColumns = isFourColumns; self.wideSpacing = wideSpacing
        self.narrowColumnSpacing = narrowColumnSpacing; self.narrowRowSpacing = narrowRowSpacing
        self.alignment = alignment; self.content = content
    }

    var body: some View {
        if isFourColumns {
            HStack(alignment: alignment, spacing: wideSpacing) {
                if items.indices.contains(0) { content(0, items[0]) }
                if items.indices.contains(1) { content(1, items[1]) }
                if items.indices.contains(2) { content(2, items[2]) }
                if items.indices.contains(3) { content(3, items[3]) }
            }
        } else {
            VStack(alignment: .leading, spacing: narrowRowSpacing) {
                HStack(alignment: alignment, spacing: narrowColumnSpacing) {
                    if items.indices.contains(0) { content(0, items[0]) }
                    if items.indices.contains(1) { content(1, items[1]) }
                }
                HStack(alignment: alignment, spacing: narrowColumnSpacing) {
                    if items.indices.contains(2) { content(2, items[2]) }
                    if items.indices.contains(3) { content(3, items[3]) }
                }
            }
        }
    }
}

internal struct UsageDetailKPITile: View {
    let label: String; let value: String; let subtitle: String?; let subtitleColor: Color?; let isDark: Bool

    nonisolated init(label: String, value: String, subtitle: String? = nil, subtitleColor: Color? = nil, isDark: Bool) {
        self.label = label; self.value = value; self.subtitle = subtitle
        self.subtitleColor = subtitleColor; self.isDark = isDark
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: HimalayaRadius.cardInner, style: .continuous)
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: label).font(.system(size: 11, weight: .medium)).foregroundStyle(HimalayaColor.textSecondary(isDark)).lineLimit(1)
            Text(verbatim: value).font(.system(size: 16, weight: .semibold)).monospacedDigit()
                .foregroundStyle(value == "—" ? HimalayaColor.textTertiary(isDark) : HimalayaColor.textPrimary(isDark))
                .lineLimit(1).minimumScaleFactor(0.75).textSelection(.enabled)
            if let subtitle, !subtitle.isEmpty {
                Text(verbatim: subtitle).font(.system(size: 10.5)).monospacedDigit()
                    .foregroundStyle(subtitleColor ?? HimalayaColor.textTertiary(isDark)).lineLimit(1)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 9)
        .frame(maxWidth: .infinity, minHeight: 58, alignment: .topLeading)
        .background(HimalayaColor.inputSurface(isDark), in: shape)
    }
}

internal extension View {
    func usageObserveWidth(_ onWidth: @escaping @MainActor (CGFloat) -> Void) -> some View {
        background(
            Color.clear.onGeometryChange(for: CGFloat.self) { @Sendable proxy in
                proxy.size.width
            } action: { width in
                guard width.isFinite, width > 0 else { return }
                onWidth(width)
            }
        )
    }
}

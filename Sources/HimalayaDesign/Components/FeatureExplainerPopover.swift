public import SwiftUI

// MARK: - Feature Explainer Kinds (v2 TOS-Compliant Set)

public enum FeatureDemoKind: Sendable, Equatable {
    case preLaunchGate
    case blockUDP
    case directOriginalLaunch
    case networkDiagnosticsScope
}

// MARK: - Authoritative Popover Trigger State Machine

/// Explicit finite state machine for hover/click progressive-disclosure popover triggers.
/// Eliminates dual-boolean conflicts: once `pinnedByClick`, hover-exit events are ignored until dismissed.
public enum PopoverTriggerState: Equatable, Sendable {
    case idle
    case hoverPresented
    case pinnedByClick

    public var isPresented: Bool {
        get { self != .idle }
        set {
            if !newValue {
                self = .idle
            } else if self == .idle {
                self = .pinnedByClick
            }
        }
    }

    public mutating func handle(_ event: PopoverTriggerEvent) {
        self = Self.next(from: self, on: event)
    }

    public static func next(
        from state: PopoverTriggerState,
        on event: PopoverTriggerEvent
    ) -> PopoverTriggerState {
        switch (state, event) {
        case (.idle, .hoverChanged(true)):
            return .hoverPresented
        case (.idle, .hoverChanged(false)), (.idle, .popoverDismissed):
            return .idle
        case (.idle, .clickToggled):
            return .pinnedByClick

        case (.hoverPresented, .hoverChanged(true)):
            return .hoverPresented
        case (.hoverPresented, .hoverChanged(false)), (.hoverPresented, .popoverDismissed):
            return .idle
        case (.hoverPresented, .clickToggled):
            return .pinnedByClick

        case (.pinnedByClick, .hoverChanged):
            return .pinnedByClick
        case (.pinnedByClick, .clickToggled), (.pinnedByClick, .popoverDismissed):
            return .idle
        }
    }
}

public enum PopoverTriggerEvent: Equatable, Sendable {
    case hoverChanged(Bool)
    case clickToggled
    case popoverDismissed
}

// MARK: - Explicit Hover Debounce & Grace State Machine (200ms open / 120ms close)

public enum PopoverHoverPhase: Equatable, Sendable {
    case idle
    case armingOpen
    case activeOnTrigger
    case closingGrace
    case activeInsidePopover

    public static let hoverOpenDelayMs: Int = 200
    public static let hoverCloseGraceMs: Int = 120

    public var isHoveringTrigger: Bool {
        self == .armingOpen || self == .activeOnTrigger
    }

    public mutating func transition(_ event: PopoverHoverEvent) -> [PopoverHoverEffect] {
        let (nextPhase, effects) = Self.next(from: self, on: event)
        self = nextPhase
        return effects
    }

    public static func next(
        from phase: PopoverHoverPhase,
        on event: PopoverHoverEvent
    ) -> (PopoverHoverPhase, [PopoverHoverEffect]) {
        switch (phase, event) {
        case (_, .reset):
            return (.idle, [.cancelTimer])

        case (.idle, .triggerHoverChanged(true)):
            return (.armingOpen, [.scheduleOpenTimer])
        case (.idle, .popoverHoverChanged(true)):
            return (.activeInsidePopover, [.cancelTimer])

        case (.armingOpen, .triggerHoverChanged(false)):
            return (.idle, [.cancelTimer])
        case (.armingOpen, .openTimerFired):
            return (.activeOnTrigger, [.emitTrigger(.hoverChanged(true))])
        case (.armingOpen, .popoverHoverChanged(true)):
            return (.activeInsidePopover, [.cancelTimer, .emitTrigger(.hoverChanged(true))])

        case (.activeOnTrigger, .triggerHoverChanged(false)):
            return (.closingGrace, [.scheduleCloseTimer])
        case (.activeOnTrigger, .popoverHoverChanged(true)):
            return (.activeInsidePopover, [.cancelTimer])

        case (.activeInsidePopover, .popoverHoverChanged(false)):
            return (.closingGrace, [.scheduleCloseTimer])
        case (.activeInsidePopover, .triggerHoverChanged(true)):
            return (.activeOnTrigger, [.cancelTimer])

        case (.closingGrace, .triggerHoverChanged(true)):
            return (.activeOnTrigger, [.cancelTimer])
        case (.closingGrace, .popoverHoverChanged(true)):
            return (.activeInsidePopover, [.cancelTimer])
        case (.closingGrace, .closeTimerFired):
            return (.idle, [.emitTrigger(.hoverChanged(false))])

        default:
            return (phase, [.none])
        }
    }
}

public enum PopoverHoverEvent: Equatable, Sendable {
    case triggerHoverChanged(Bool)
    case popoverHoverChanged(Bool)
    case openTimerFired
    case closeTimerFired
    case reset
}

public enum PopoverHoverEffect: Equatable, Sendable {
    case none
    case scheduleOpenTimer
    case cancelTimer
    case scheduleCloseTimer
    case emitTrigger(PopoverTriggerEvent)
}

// MARK: - Unified 24×24pt Visual / 44×44pt Hit-Target Help Popover Trigger

/// Shared `?` progressive-disclosure trigger used by `FeatureDemoTrigger` and Usage methodology popovers.
/// Enforces unified `24×24pt` circular visual, `44×44pt` hit target, 5 interaction states, and `PopoverHoverPhase`.
public struct HimalayaHelpPopoverTrigger<PopoverContent: View>: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled

    public let accessibilityLabelText: String
    public let helpText: String
    public let arrowEdge: Edge
    public let preferDarkPopover: Bool
    private let popoverContent: () -> PopoverContent

    @State private var triggerState: PopoverTriggerState = .idle
    @State private var hoverPhase: PopoverHoverPhase = .idle
    @State private var hoverTimerTask: Task<Void, Never>?
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    public init(
        accessibilityLabel: String,
        helpText: String? = nil,
        arrowEdge: Edge = .trailing,
        preferDarkPopover: Bool = false,
        @ViewBuilder content: @escaping () -> PopoverContent
    ) {
        self.accessibilityLabelText = accessibilityLabel
        self.helpText = helpText ?? accessibilityLabel
        self.arrowEdge = arrowEdge
        self.preferDarkPopover = preferDarkPopover
        self.popoverContent = content
    }

    public var body: some View {
        let isDark = colorScheme == .dark
        let increasedContrast = colorSchemeContrast == .increased
        let shape = Circle()
        let activeHighlight = (hoverPhase.isHoveringTrigger || triggerState.isPresented) && isEnabled

        Button(action: handleClick) {
            HimalayaIcon("questionmark.circle", size: 13)
                .foregroundStyle(
                    activeHighlight
                        ? HimalayaColor.textPrimary(isDark)
                        : HimalayaColor.textTertiary(isDark)
                )
                .frame(width: 24, height: 24)
                .background(
                    activeHighlight ? HimalayaColor.hoverNeutral(isDark) : Color.clear,
                    in: shape
                )
                .overlay(
                    ZStack {
                        shape.strokeBorder(
                            activeHighlight
                                ? HimalayaColor.borderSubtle(isDark, increasedContrast: increasedContrast)
                                : Color.clear,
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
        .opacity(isEnabled ? 1.0 : HimalayaOpacity.disabled)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: activeHighlight)
        .accessibilityLabel(accessibilityLabelText)
        .help(helpText)
        .onHover { hovering in
            guard isEnabled else {
                applyHoverEvent(.reset)
                return
            }
            guard triggerState != .pinnedByClick else { return }
            applyHoverEvent(.triggerHoverChanged(hovering))
        }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
        .onChange(of: triggerState) { _, newState in
            if newState == .idle {
                applyHoverEvent(.reset)
            }
        }
        .onDisappear {
            hoverTimerTask?.cancel()
            hoverTimerTask = nil
            hoverPhase = .idle
        }
        .popover(isPresented: $triggerState.isPresented, arrowEdge: arrowEdge) {
            PopoverHoverContainer(
                preferDarkPopover: preferDarkPopover,
                onHoverChanged: { hovering in
                    guard triggerState != .pinnedByClick else { return }
                    applyHoverEvent(.popoverHoverChanged(hovering))
                },
                content: popoverContent
            )
        }
    }

    private func handleClick() {
        guard isEnabled else { return }
        HimalayaHaptics.tap()
        hoverTimerTask?.cancel()
        hoverTimerTask = nil
        hoverPhase = .idle
        triggerState.handle(.clickToggled)
    }

    private func applyHoverEvent(_ event: PopoverHoverEvent) {
        let effects = hoverPhase.transition(event)
        for effect in effects {
            switch effect {
            case .none:
                break
            case .cancelTimer:
                hoverTimerTask?.cancel()
                hoverTimerTask = nil
            case .scheduleOpenTimer:
                hoverTimerTask?.cancel()
                hoverTimerTask = Task { @MainActor in
                    do {
                        try await Task.sleep(for: .milliseconds(PopoverHoverPhase.hoverOpenDelayMs))
                    } catch {
                        return
                    }
                    guard !Task.isCancelled, triggerState != .pinnedByClick else { return }
                    applyHoverEvent(.openTimerFired)
                }
            case .scheduleCloseTimer:
                hoverTimerTask?.cancel()
                hoverTimerTask = Task { @MainActor in
                    do {
                        try await Task.sleep(for: .milliseconds(PopoverHoverPhase.hoverCloseGraceMs))
                    } catch {
                        return
                    }
                    guard !Task.isCancelled, triggerState != .pinnedByClick else { return }
                    applyHoverEvent(.closeTimerFired)
                }
            case .emitTrigger(let triggerEvent):
                triggerState.handle(triggerEvent)
            }
        }
    }
}

private struct PopoverHoverContainer<Content: View>: View {
    let preferDarkPopover: Bool
    let onHoverChanged: (Bool) -> Void
    let content: () -> Content

    var body: some View {
        if preferDarkPopover {
            content()
                .onHover(perform: onHoverChanged)
                .preferredColorScheme(.dark)
        } else {
            content()
                .onHover(perform: onHoverChanged)
        }
    }
}

// MARK: - Feature Demo Trigger & Dark Card

/// Progressive disclosure hover/click trigger that reveals a dark-surface animated mechanism popover.
public struct FeatureDemoTrigger: View {
    @Environment(\.himalayaTheme) private var theme

    public let kind: FeatureDemoKind
    public let title: String
    public let subtitle: String

    public init(kind: FeatureDemoKind, title: String, subtitle: String) {
        self.kind = kind
        self.title = title
        self.subtitle = subtitle
    }

    public var body: some View {
        let accent = theme.accent
        HimalayaHelpPopoverTrigger(
            accessibilityLabel: title,
            helpText: title,
            arrowEdge: .trailing,
            preferDarkPopover: true
        ) {
            FeatureDemoPopoverCard(kind: kind, title: title, subtitle: subtitle, accent: accent)
        }
    }
}

private struct FeatureDemoPopoverCard: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.controlActiveState) private var controlActiveState

    let kind: FeatureDemoKind
    let title: String
    let subtitle: String
    let accent: Color

    @State private var pulse = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Circle()
                    .fill(accent)
                    .frame(width: 7, height: 7)
                    .scaleEffect(pulse ? 1.25 : 0.9)
                Text(title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(Color.white)
            }

            FeatureDemoVisual(kind: kind, accent: accent, pulse: pulse)
                .frame(height: 54)
                .frame(maxWidth: .infinity)
                .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.10), lineWidth: 1)
                        .allowsHitTesting(false)
                )

            Text(subtitle)
                .font(.system(size: 11.5))
                .foregroundStyle(Color.white.opacity(0.75))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(width: 268)
        .background(Color(red: 0.085, green: 0.095, blue: 0.120))
        .preferredColorScheme(.dark)
        .onAppear(perform: syncPulseAnimation)
        .onDisappear(perform: stopPulseAnimation)
        .onChange(of: reduceMotion) { _, _ in
            syncPulseAnimation()
        }
        .onChange(of: controlActiveState) { _, _ in
            syncPulseAnimation()
        }
    }

    private func syncPulseAnimation() {
        guard !reduceMotion && controlActiveState != .inactive else {
            stopPulseAnimation()
            return
        }
        pulse = false
        withAnimation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true)) {
            pulse = true
        }
    }

    private func stopPulseAnimation() {
        withAnimation(.linear(duration: 0.01)) {
            pulse = false
        }
    }
}

private struct FeatureDemoVisual: View {
    let kind: FeatureDemoKind
    let accent: Color
    let pulse: Bool

    var body: some View {
        switch kind {
        case .preLaunchGate:
            HStack(spacing: 10) {
                FeatureDemoBadge(text: "APP", color: .white.opacity(0.85))
                Image(systemName: "arrow.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(accent)
                    .offset(x: pulse ? 2 : -2)
                FeatureDemoBadge(text: "PRE-LAUNCH GATE", color: accent)
                Image(systemName: "checkmark.shield.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(Color(red: 0.25, green: 0.80, blue: 0.52))
            }
        case .blockUDP:
            HStack(spacing: 10) {
                FeatureDemoBadge(text: "QUIC / UDP", color: Color(red: 0.96, green: 0.41, blue: 0.41))
                Image(systemName: "xmark.octagon.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(Color(red: 0.96, green: 0.41, blue: 0.41))
                    .scaleEffect(pulse ? 1.08 : 0.95)
                FeatureDemoBadge(text: "DISABLED", color: .white.opacity(0.76))
            }
        case .directOriginalLaunch:
            HStack(spacing: 10) {
                FeatureDemoBadge(text: "ORIGINAL", color: .white.opacity(0.85))
                Image(systemName: "arrow.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(accent)
                    .offset(x: pulse ? 2 : -2)
                FeatureDemoBadge(text: "PROXY FLAGS", color: accent)
                Image(systemName: "checkmark.seal.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(Color(red: 0.25, green: 0.80, blue: 0.52))
            }
        case .networkDiagnosticsScope:
            HStack(spacing: 10) {
                FeatureDemoBadge(text: "5 PROBES", color: accent)
                Image(systemName: "waveform.path.ecg")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color(red: 0.25, green: 0.80, blue: 0.52))
                    .scaleEffect(pulse ? 1.08 : 0.95)
                FeatureDemoBadge(text: "PUBLIC NET", color: .white.opacity(0.85))
            }
        }
    }
}

private struct FeatureDemoBadge: View {
    let text: String
    let color: Color

    var body: some View {
        Text(verbatim: text)
            .font(.system(size: 10, weight: .semibold, design: .monospaced))
            .foregroundStyle(color)
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(color.opacity(0.14), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
    }
}

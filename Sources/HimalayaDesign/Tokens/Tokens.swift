public import SwiftUI
import AppKit

/// Authoritative system-wide control height ladder.
/// Visual border height MUST stay strictly separated from invisible 44pt hit targets.
public enum HimalayaControlHeight {
    /// Unified visual border height for all inline & header controls (buttons, inputs, segmented controls, menus, status pills).
    public static let standard: CGFloat = 34
    /// Hero stage primary CTA only (e.g., Antigravity Hero Launch).
    public static let hero: CGFloat = 40
    /// Read-only protocol & semantic badges (`HimalayaBadge`, `ProtocolBadge`, `HimalayaLatencyCapsule`).
    public static let badge: CGFloat = 24
    /// Minimum list row height guaranteeing 7pt vertical breathing room around every 34pt control.
    public static let rowMin: CGFloat = 48
}

/// Authoritative input widths for single-line form setting rows.
public enum HimalayaFieldWidth {
    public static let host: CGFloat = 204
    public static let port: CGFloat = 112
}

public enum HimalayaHitTarget {
    /// Minimum invisible hit area around interactive controls, icon buttons, swatches, and sidebar toggles.
    public static let minimum: CGFloat = 44
}

public enum HimalayaSpacing {
    public static let xxs: CGFloat = 4
    public static let xs: CGFloat = 6
    public static let sm: CGFloat = 8
    public static let md: CGFloat = 12
    public static let lg: CGFloat = 16
    public static let xl: CGFloat = 20
    public static let xxl: CGFloat = 24
}

/// Strictly concentric radius system: `cardOuter = cardInner + cardPadding` (20 = 8 + 12).
public enum HimalayaRadius {
    public static let cardInner: CGFloat = 8
    public static let cardPadding: CGFloat = 12
    public static let cardOuter: CGFloat = 20
    public static let control: CGFloat = 9
    public static let segmentThumb: CGFloat = 6.5
    public static let badge: CGFloat = 12
}

/// Authoritative global opacity tokens (eliminates fragmented 0.45 / 0.48 / 0.5 / 0.55 disabled states).
public enum HimalayaOpacity {
    /// Unified disabled state opacity across all controls.
    public static let disabled: Double = 0.48
    /// Dimmed sidebar content opacity when the host window is inactive.
    public static let inactiveWindowSidebar: Double = 0.72
}

/// Three-tier sub-250ms motion system (transform & opacity only; always gated by `reduceMotion`).
public enum HimalayaMotion {
    public static let pressDuration: Double = 0.10
    public static let fastDuration: Double = 0.16
    public static let standardDuration: Double = 0.22

    /// Tactile press / toggle spring (`0.10s`, zero overshoot).
    public static func press(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .snappy(duration: pressDuration, extraBounce: 0)
    }

    /// State transition curve (`0.16s` easeOut for hover, badges, titlebar cover).
    public static func fast(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .easeOut(duration: fastDuration)
    }

    /// Spatial & slider curve (`0.22s` smooth for sidebar rail, segmented thumb, card disclosure).
    public static func standard(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .smooth(duration: standardDuration)
    }
}

/// Shared coordinate space identifier for shell & `--gui-smoke` geometry probes.
public enum HimalayaShellCoordinateSpace {
    public static let name = "HimalayaAppShellSpace"
}

/// Semantic UI elements reported through `SmokeLayoutProbe` during `--gui-smoke` verification.
public enum SmokeLayoutElement: Sendable, Equatable, Hashable {
    case pageHeaderTitle(String)
    case antigravityHeroButton
    case antigravityDiagnosticsButton
    case settingsUpdateRow
    case settingsUpdateVersion
    case settingsUpdateAction
    case logsScrollToTopPill
}

/// Zero-overhead runtime geometry probe (`nil` in production; injected by `--gui-smoke`).
public struct SmokeLayoutProbe: Sendable {
    private let handler: @MainActor @Sendable (SmokeLayoutElement, CGRect) -> Void

    public init(_ handler: @escaping @MainActor @Sendable (SmokeLayoutElement, CGRect) -> Void) {
        self.handler = handler
    }

    @MainActor
    public func report(_ element: SmokeLayoutElement, frame: CGRect) {
        handler(element, frame)
    }
}

private struct SmokeLayoutProbeKey: EnvironmentKey {
    static let defaultValue: SmokeLayoutProbe? = nil
}

/// Scroll offset reporter injected by `AppShellView` to drive the titlebar scroll-edge cover.
/// Negative offsets indicate distance scrolled downward from the top (e.g., `-20.0pt` triggers cover).
public struct HimalayaScrollOffsetObserver: Sendable {
    private let handler: @MainActor @Sendable (CGFloat) -> Void

    public init(_ handler: @escaping @MainActor @Sendable (CGFloat) -> Void) {
        self.handler = handler
    }

    @MainActor
    public func report(offset: CGFloat) {
        handler(offset)
    }
}

private struct HimalayaScrollOffsetObserverKey: EnvironmentKey {
    static let defaultValue: HimalayaScrollOffsetObserver? = nil
}

extension EnvironmentValues {
    public var smokeLayoutProbe: SmokeLayoutProbe? {
        get { self[SmokeLayoutProbeKey.self] }
        set { self[SmokeLayoutProbeKey.self] = newValue }
    }

    public var himalayaScrollOffsetObserver: HimalayaScrollOffsetObserver? {
        get { self[HimalayaScrollOffsetObserverKey.self] }
        set { self[HimalayaScrollOffsetObserverKey.self] = newValue }
    }
}

public extension View {
    /// Reports this view's frame in `HimalayaShellCoordinateSpace.name` when a `SmokeLayoutProbe` is active.
    func smokeLayoutReport(_ element: SmokeLayoutElement, using probe: SmokeLayoutProbe?) -> some View {
        onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .named(HimalayaShellCoordinateSpace.name))
        } action: { frame in
            probe?.report(element, frame: frame)
        }
    }
}

/// Guards custom keyboard handlers against interfering with active IME composition or the macOS Emoji & Symbols panel.
public enum HimalayaKeyboardSafety {
    /// Returns `true` only when no marked IME text is active and no macOS character/emoji popover (`NSPanelViewBridge`) is visible.
    @MainActor
    public static func canHandleCustomKeyEvent() -> Bool {
        guard let app = NSApp else { return true }
        if let inputClient = app.keyWindow?.firstResponder as? any NSTextInputClient,
           inputClient.hasMarkedText() {
            return false
        }
        let isCharacterPanelVisible = app.windows.contains { window in
            window.className == "NSPanelViewBridge" && window.isVisible
        }
        return !isCharacterPanelVisible
    }
}

/// Evaluates whether the active focus transition originated from explicit keyboard navigation
/// (or VoiceOver) rather than pointer clicks or automatic AppKit first-responder restoration
/// on window activation / sheet dismissal / view teardown.
public enum HimalayaFocusOrigin {
    public nonisolated static func isKeyboardFocusEvent(
        _ eventType: NSEvent.EventType?,
        voiceOverEnabled: Bool = false
    ) -> Bool {
        if voiceOverEnabled {
            return true
        }
        guard let eventType else { return false }
        switch eventType {
        case .keyDown, .keyUp:
            return true
        default:
            return false
        }
    }

    @MainActor
    public static func isKeyboardOrProgrammaticFocus() -> Bool {
        isKeyboardFocusEvent(
            NSApp?.currentEvent?.type,
            voiceOverEnabled: NSWorkspace.shared.isVoiceOverEnabled
        )
    }
}

/// Concentric 2pt keyboard focus ring drawn outside a control's visual border (inside step 3 `.overlay`, before step 4 `44pt` hit target).
/// Automatically hides when the host window is inactive (`controlActiveState == .inactive`).
public struct HimalayaFocusRing<S: InsettableShape>: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.controlActiveState) private var controlActiveState

    public let shape: S
    public let isVisible: Bool
    public let isSolidSurface: Bool

    public nonisolated init(shape: S, isVisible: Bool, isSolidSurface: Bool = false) {
        self.shape = shape
        self.isVisible = isVisible
        self.isSolidSurface = isSolidSurface
    }

    public var body: some View {
        let active = isVisible && controlActiveState != .inactive
        let isDark = colorScheme == .dark

        ZStack {
            if isSolidSurface {
                shape
                    .inset(by: -1.5)
                    .strokeBorder(HimalayaColor.canvas(isDark), lineWidth: 1.5)
                shape
                    .inset(by: -3.5)
                    .strokeBorder(theme.accent, lineWidth: 2)
            } else {
                shape
                    .inset(by: -2)
                    .strokeBorder(theme.accent, lineWidth: 2)
            }
        }
        .opacity(active ? 1 : 0)
        .allowsHitTesting(false)
    }
}

/// Unified utility SF Symbol helper (consistent `.medium` weight across the app).
public struct HimalayaIcon: View {
    public let systemName: String
    public let size: CGFloat

    public nonisolated init(_ systemName: String, size: CGFloat = 13) {
        self.systemName = systemName
        self.size = size
    }

    public var body: some View {
        Image(systemName: systemName)
            .font(.system(size: size, weight: .medium))
            .symbolRenderingMode(.monochrome)
    }
}

public import SwiftUI
public import HimalayaCore

// MARK: - Network Route Strip (reusable "how will this download reach the internet" status row)

/// User intents emitted by `NetworkRouteStrip`; the host maps them onto its own proxy / pre-flight actions.
public enum NetworkRouteStripAction: Sendable, Hashable {
    case autoDetect, importSystem, openSettings, tryDirect, recheck
    case setMirrorConfirmed(Bool)
}

/// Localized copy injected by the host so `HimalayaDesign` never depends on the App's `L10n`.
public struct NetworkRouteStripStrings: Sendable {
    public let unconfigured: String
    public let checking: String
    public let proxyReady: @Sendable (_ endpoint: String) -> String
    public let proxyUnreachable: @Sendable (_ endpoint: String) -> String
    public let socks5Only: @Sendable (_ endpoint: String) -> String
    public let socks5OnlyDetail: String
    public let directReady: String
    public let directBlocked: String
    public let mirrorToggle: String
    public let mirrorDetail: String
    public let autoDetect: String
    public let importSystem: String
    public let openSettings: String
    public let tryDirect: String
    public let recheck: String
    public let change: String
    public let more: String

    public init(
        unconfigured: String, checking: String,
        proxyReady: @escaping @Sendable (String) -> String, proxyUnreachable: @escaping @Sendable (String) -> String,
        socks5Only: @escaping @Sendable (String) -> String, socks5OnlyDetail: String,
        directReady: String, directBlocked: String, mirrorToggle: String, mirrorDetail: String,
        autoDetect: String, importSystem: String, openSettings: String, tryDirect: String, recheck: String,
        change: String, more: String
    ) {
        self.unconfigured = unconfigured; self.checking = checking
        self.proxyReady = proxyReady; self.proxyUnreachable = proxyUnreachable
        self.socks5Only = socks5Only; self.socks5OnlyDetail = socks5OnlyDetail
        self.directReady = directReady; self.directBlocked = directBlocked
        self.mirrorToggle = mirrorToggle; self.mirrorDetail = mirrorDetail
        self.autoDetect = autoDetect; self.importSystem = importSystem; self.openSettings = openSettings
        self.tryDirect = tryDirect; self.recheck = recheck; self.change = change; self.more = more
    }

    func title(for action: NetworkRouteStripAction) -> String {
        switch action {
        case .autoDetect: autoDetect
        case .importSystem: importSystem
        case .openSettings: openSettings
        case .tryDirect: tryDirect
        case .recheck: recheck
        case .setMirrorConfirmed: mirrorToggle
        }
    }
}

/// Pure, unit-testable mapping from `ColabToolchainPreflightRoute` to what the strip shows.
public struct NetworkRouteStripLayout: Sendable, Equatable {
    public enum Tone: Sendable, Equatable { case neutral, green, amber }
    public enum MenuStyle: Sendable, Equatable { case change, overflow }

    /// `nil` while checking (the slot shows the 150ms-gated spinner instead of a dot).
    public let tone: Tone?
    public let buttons: [NetworkRouteStripAction]
    public let menu: [NetworkRouteStripAction]
    public let menuStyle: MenuStyle
    public let showsMirrorToggle: Bool

    public static func resolve(_ route: ColabToolchainPreflightRoute) -> NetworkRouteStripLayout {
        switch route {
        case .unconfigured:
            Self(tone: .neutral, buttons: [.autoDetect, .importSystem], menu: [.openSettings, .tryDirect], menuStyle: .overflow, showsMirrorToggle: false)
        case .checking:
            Self(tone: nil, buttons: [], menu: [], menuStyle: .overflow, showsMirrorToggle: false)
        case .proxyReady:
            Self(tone: .green, buttons: [], menu: [.recheck, .autoDetect, .importSystem, .openSettings], menuStyle: .change, showsMirrorToggle: false)
        case .proxyUnreachable:
            Self(tone: .amber, buttons: [.recheck, .autoDetect], menu: [.openSettings], menuStyle: .overflow, showsMirrorToggle: false)
        case .socks5Only(_, let verified):
            Self(tone: verified ? .green : .amber, buttons: [.autoDetect, .openSettings], menu: [.recheck], menuStyle: .overflow, showsMirrorToggle: false)
        case .directReady:
            Self(tone: .neutral, buttons: [], menu: [.recheck, .autoDetect, .importSystem, .openSettings], menuStyle: .change, showsMirrorToggle: false)
        case .directBlocked:
            Self(tone: .amber, buttons: [.autoDetect], menu: [.recheck, .openSettings], menuStyle: .overflow, showsMirrorToggle: true)
        }
    }
}

/// One-row download-route status (dot + plain-language sentence + the one or two actions that fix it).
/// Sits in `HimalayaSheetChrome`'s status strip; collapses to two lines when the width cannot fit the actions.
public struct NetworkRouteStrip: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.himalayaTheme) private var theme

    public let route: ColabToolchainPreflightRoute
    public let strings: NetworkRouteStripStrings
    /// The action currently in flight (its button shows a spinner; all strip actions are disabled meanwhile).
    public let busyAction: NetworkRouteStripAction?
    /// Optional low-key line under the status (e.g. "no local proxy found").
    public let note: String?
    public let onAction: @MainActor @Sendable (NetworkRouteStripAction) -> Void

    @State private var isCompactForSingleControl = false
    @State private var isCompactForTwoButtons = true
    @State private var hasMeasuredWidth = false

    public init(
        route: ColabToolchainPreflightRoute,
        strings: NetworkRouteStripStrings,
        busyAction: NetworkRouteStripAction? = nil,
        note: String? = nil,
        onAction: @escaping @MainActor @Sendable (NetworkRouteStripAction) -> Void
    ) {
        self.route = route; self.strings = strings; self.busyAction = busyAction; self.note = note; self.onAction = onAction
    }

    public var body: some View {
        let isDark = colorScheme == .dark
        let layout = NetworkRouteStripLayout.resolve(route)
        let hasControls = !layout.buttons.isEmpty || !layout.menu.isEmpty
        let isStacked = hasControls && (layout.buttons.count >= 2 ? isCompactForTwoButtons : isCompactForSingleControl)

        VStack(alignment: .leading, spacing: 8) {
            if isStacked {
                VStack(alignment: .leading, spacing: 8) {
                    statusLabel(layout: layout, isDark: isDark)
                    HStack(spacing: 8) { controls(layout: layout) }
                        .padding(.leading, LeadingIndicatorSlot.slotSize + 8)
                }
            } else {
                HStack(spacing: 10) {
                    statusLabel(layout: layout, isDark: isDark)
                    Spacer(minLength: 8)
                    controls(layout: layout)
                }
            }
            if layout.showsMirrorToggle {
                mirrorToggle(isDark: isDark)
            }
            if let note, !note.isEmpty {
                Text(note)
                    .font(.system(size: 11.5)).foregroundStyle(HimalayaColor.textTertiary(isDark))
                    .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, LeadingIndicatorSlot.slotSize + 8)
            }
        }
        .padding(.horizontal, HimalayaSheetChromeMetrics.horizontalPadding)
        .padding(.vertical, 10)
        .frame(minHeight: HimalayaControlHeight.rowMin)
        .onGeometryChange(for: CGFloat.self) { @Sendable proxy in
            proxy.size.width
        } action: { width in
            updateWidthBreakpoints(width: width)
        }
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: route)
    }

    private func updateWidthBreakpoints(width: CGFloat) {
        guard width > 0 else { return }
        if !hasMeasuredWidth {
            hasMeasuredWidth = true
            isCompactForSingleControl = width < 400
            isCompactForTwoButtons = width < 540
            return
        }
        if isCompactForSingleControl {
            if width >= 412 { isCompactForSingleControl = false }
        } else if width < 400 {
            isCompactForSingleControl = true
        }
        if isCompactForTwoButtons {
            if width >= 552 { isCompactForTwoButtons = false }
        } else if width < 540 {
            isCompactForTwoButtons = true
        }
    }

    // MARK: Pieces

    private func statusLabel(layout: NetworkRouteStripLayout, isDark: Bool) -> some View {
        let title = Self.title(for: route, strings: strings)
        let detail: String? = if case .socks5Only = route { strings.socks5OnlyDetail } else { nil }
        return HStack(alignment: .top, spacing: 8) {
            LeadingIndicatorSlot(
                idleContent: .dot(color: dotColor(layout.tone, isDark: isDark), diameter: 7),
                isLoading: route == .checking,
                checkmarkColor: HimalayaColor.statusGreen(isDark)
            )
            .padding(.top, 1)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 12.5, weight: .medium)).foregroundStyle(HimalayaColor.textPrimary(isDark))
                    .lineLimit(1).truncationMode(.middle)
                if let detail {
                    Text(detail)
                        .font(.system(size: 11.5)).foregroundStyle(HimalayaColor.textSecondary(isDark))
                        .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func controls(layout: NetworkRouteStripLayout) -> some View {
        let isBusy = busyAction != nil
        let strings = self.strings
        let busyAction = self.busyAction
        let onAction = self.onAction
        ForEach(layout.buttons, id: \.self) { @Sendable action in
            NetworkRouteActionButton(
                title: strings.title(for: action),
                isLoading: busyAction == action,
                isDisabled: isBusy
            ) {
                onAction(action)
            }
        }
        if !layout.menu.isEmpty {
            switch layout.menuStyle {
            case .overflow:
                HimalayaIconMenuButton(systemImage: "ellipsis", helpText: strings.more, isDisabled: isBusy) { menuItems(layout.menu) }
            case .change:
                HimalayaMenuButton(strings.change, isDisabled: isBusy) { menuItems(layout.menu) }
                    .fixedSize()
                    .help(strings.change)
            }
        }
    }

    @ViewBuilder
    private func menuItems(_ actions: [NetworkRouteStripAction]) -> some View {
        let strings = self.strings
        let onAction = self.onAction
        ForEach(actions, id: \.self) { @Sendable action in
            NetworkRouteMenuButton(title: strings.title(for: action)) {
                onAction(action)
            }
        }
    }

    private func mirrorToggle(isDark: Bool) -> some View {
        let confirmed: Bool = if case .directBlocked(true) = route { true } else { false }
        let isBusy = busyAction != nil
        return Button {
            guard !isBusy else { return }
            HimalayaHaptics.tap()
            onAction(.setMirrorConfirmed(!confirmed))
        } label: {
            HStack(alignment: .top, spacing: 7) {
                HimalayaIcon(confirmed ? "checkmark.square.fill" : "square", size: 14)
                    .foregroundStyle(confirmed ? theme.accent : HimalayaColor.textSecondary(isDark))
                    .padding(.top, 1)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(strings.mirrorToggle).font(.system(size: 12.5)).foregroundStyle(HimalayaColor.textPrimary(isDark))
                    Text(strings.mirrorDetail).font(.system(size: 11.5)).foregroundStyle(HimalayaColor.textTertiary(isDark))
                        .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle(isActive: !isBusy))
        .disabled(isBusy)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(confirmed ? .isSelected : [])
        .padding(.leading, LeadingIndicatorSlot.slotSize + 8)
    }

    private func dotColor(_ tone: NetworkRouteStripLayout.Tone?, isDark: Bool) -> Color {
        switch tone {
        case .green: HimalayaColor.statusGreen(isDark)
        case .amber: HimalayaColor.statusAmber(isDark)
        case .neutral, nil: HimalayaColor.textTertiary(isDark)
        }
    }

    public static func title(for route: ColabToolchainPreflightRoute, strings: NetworkRouteStripStrings) -> String {
        switch route {
        case .unconfigured: strings.unconfigured
        case .checking: strings.checking
        case .proxyReady(let ep): strings.proxyReady(ep)
        case .proxyUnreachable(let ep): strings.proxyUnreachable(ep)
        case .socks5Only(let ep, _): strings.socks5Only(ep)
        case .directReady: strings.directReady
        case .directBlocked: strings.directBlocked
        }
    }
}

private struct NetworkRouteActionButton: View {
    let title: String
    let isLoading: Bool
    let isDisabled: Bool
    let action: @MainActor @Sendable () -> Void

    nonisolated init(title: String, isLoading: Bool, isDisabled: Bool, action: @escaping @MainActor @Sendable () -> Void) {
        self.title = title; self.isLoading = isLoading; self.isDisabled = isDisabled; self.action = action
    }

    var body: some View {
        HimalayaSecondaryButton(title, isLoading: isLoading, isDisabled: isDisabled, action: action)
            .fixedSize()
    }
}

private struct NetworkRouteMenuButton: View {
    let title: String
    let action: @MainActor @Sendable () -> Void

    nonisolated init(title: String, action: @escaping @MainActor @Sendable () -> Void) {
        self.title = title; self.action = action
    }

    var body: some View {
        Button(title, action: action)
    }
}

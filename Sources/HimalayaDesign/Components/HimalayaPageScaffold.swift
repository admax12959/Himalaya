public import SwiftUI

// MARK: - Unified Page Scaffold Metrics & Responsive Header Density

public enum HimalayaPageMetrics {
    public static let readingMaxWidth: CGFloat = 960
    public static let maxContentWidth: CGFloat = readingMaxWidth
    public static let horizontalPadding: CGFloat = 28
    public static let topPadding: CGFloat = 18
    public static let bottomPadding: CGFloat = 24
    public static let sectionSpacing: CGFloat = 16
    public static let toolbarSpacing: CGFloat = 10
    public static let headerIconSize: CGFloat = 20
    public static let inlineBreakpoint: CGFloat = 560
    public static let compactBreakpoint: CGFloat = 440
    /// Total hysteresis deadband width (~14pt, ±7pt around each breakpoint) preventing 1px resize jitter.
    public static let headerDensityHysteresis: CGFloat = 14
    /// Negative top-relative scroll offset (in pt) past which the pinned header hairline fades in.
    public static let scrollSeparatorThreshold: CGFloat = -4
}

/// Content width semantics shared by `HimalayaPageScaffold`.
/// All workspace modules share a unified leading anchor (`28pt` from the sidebar divider)
/// and full-width pinned headers; `.reading` fills `640–1169pt` windows symmetrically (`28pt:28pt`)
/// and caps form eye-travel at `960pt` on ultrawide screens.
public enum HimalayaPageWidthPolicy: Sendable, Equatable {
    /// Control and settings pages: `960pt` outer max width (`904pt` inner) so default `1080pt` windows
    /// stay symmetrically full-bleed while ultrawide viewports keep label-to-control eye travel comfortable.
    case reading
    /// Data-dense workbench pages (Usage, Logs): left-anchored full width (`maxWidth: .infinity`).
    case workbench

    public var maxWidth: CGFloat {
        switch self {
        case .reading:
            return HimalayaPageMetrics.readingMaxWidth
        case .workbench:
            return .infinity
        }
    }
}

public enum HimalayaPageLayoutMode: Sendable, Equatable {
    /// Wraps page body below the pinned header inside `HimalayaScrollView` and reports vertical scroll offset.
    case scrolling
    /// Fills remaining viewport height below the pinned header without an outer scroll view (for AppKit virtualized tables).
    case fillViewport
}

/// Deterministic 3-tier header density driven by `.onGeometryChange` with hysteresis (never dynamic multi-pass layout).
public enum HimalayaHeaderDensity: Sendable, Equatable {
    case inline
    case compact
    case stacked

    /// Initial stateless classification used on first geometry measurement.
    public static func classify(contentWidth: CGFloat) -> HimalayaHeaderDensity {
        if contentWidth >= HimalayaPageMetrics.inlineBreakpoint {
            return .inline
        }
        if contentWidth >= HimalayaPageMetrics.compactBreakpoint {
            return .compact
        }
        return .stacked
    }

    /// Hysteresis-guarded transition preventing 1px boundary thrashing across `inlineBreakpoint` and `compactBreakpoint`.
    public static func classify(
        contentWidth: CGFloat,
        current: HimalayaHeaderDensity
    ) -> HimalayaHeaderDensity {
        let halfBand = HimalayaPageMetrics.headerDensityHysteresis / 2.0
        let inlineExit = HimalayaPageMetrics.inlineBreakpoint - halfBand
        let inlineEnter = HimalayaPageMetrics.inlineBreakpoint + halfBand
        let compactExit = HimalayaPageMetrics.compactBreakpoint - halfBand
        let compactEnter = HimalayaPageMetrics.compactBreakpoint + halfBand

        switch current {
        case .inline:
            if contentWidth < compactExit {
                return .stacked
            }
            if contentWidth < inlineExit {
                return .compact
            }
            return .inline

        case .compact:
            if contentWidth >= inlineEnter {
                return .inline
            }
            if contentWidth < compactExit {
                return .stacked
            }
            return .compact

        case .stacked:
            if contentWidth >= inlineEnter {
                return .inline
            }
            if contentWidth >= compactEnter {
                return .compact
            }
            return .stacked
        }
    }
}

private enum HimalayaCenterSlotPlacement: Equatable, Sendable {
    case unmeasured
    case secondRow
    case inline

    static let inlineBreakpoint: CGFloat = 740
    static let hysteresisHalfBand: CGFloat = HimalayaPageMetrics.headerDensityHysteresis / 2.0

    var isInline: Bool {
        self == .inline
    }

    static func classify(contentWidth: CGFloat, current: HimalayaCenterSlotPlacement) -> HimalayaCenterSlotPlacement {
        guard contentWidth.isFinite, contentWidth > 0 else { return current }
        switch current {
        case .unmeasured:
            return contentWidth >= inlineBreakpoint ? .inline : .secondRow
        case .inline:
            return contentWidth < (inlineBreakpoint - hysteresisHalfBand) ? .secondRow : .inline
        case .secondRow:
            return contentWidth >= (inlineBreakpoint + hysteresisHalfBand) ? .inline : .secondRow
        }
    }
}

// MARK: - Unified Page Scaffold (One-Way Dependency: Never Imports HimalayaApp)

/// Authoritative page shell shared by all 5 workspace modules.
/// Guarantees full-bleed pinned headers across both `.scrolling` and `.fillViewport` modes,
/// unified left-anchored alignment (`28pt` horizontal margins, zero cross-page title drift),
/// explicit `.reading` (`960pt`) vs `.workbench` (full width) width semantics, optional `pinnedSubheader`
/// toolbar slot, hysteresis-guarded 3-tier narrow-window degradation, scroll-revealed 1px hairline separator,
/// and `--gui-smoke` title probes.
public struct HimalayaPageScaffold<
    LeadingIcon: View,
    BadgeSlot: View,
    CenterSlot: View,
    StatusSlot: View,
    UtilitiesSlot: View,
    SecondarySlot: View,
    PrimarySlot: View,
    OverflowMenu: View,
    PinnedSubheader: View,
    Content: View
>: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.displayScale) private var displayScale
    @Environment(\.smokeLayoutProbe) private var smokeLayoutProbe
    @Environment(\.himalayaScrollOffsetObserver) private var scrollOffsetObserver

    public let moduleKey: String
    public let title: String
    public let layoutMode: HimalayaPageLayoutMode
    public let widthPolicy: HimalayaPageWidthPolicy
    public let overflowHelpText: String

    private let leadingIcon: LeadingIcon
    private let badgeSlot: BadgeSlot
    private let centerSlot: CenterSlot
    private let statusSlot: StatusSlot
    private let utilitiesSlot: UtilitiesSlot
    private let secondarySlot: SecondarySlot
    private let primarySlot: PrimarySlot
    private let overflowMenu: OverflowMenu
    private let pinnedSubheader: PinnedSubheader
    private let content: Content

    @State private var headerDensity: HimalayaHeaderDensity = .inline
    @State private var hasMeasuredHeaderWidth = false
    @State private var centerSlotPlacement: HimalayaCenterSlotPlacement = .unmeasured
    @State private var showScrollSeparator = false

    public init(
        moduleKey: String,
        title: String,
        layoutMode: HimalayaPageLayoutMode = .scrolling,
        widthPolicy: HimalayaPageWidthPolicy = .reading,
        overflowHelpText: String = "More",
        @ViewBuilder leadingIcon: () -> LeadingIcon,
        @ViewBuilder badgeSlot: () -> BadgeSlot,
        @ViewBuilder centerSlot: () -> CenterSlot,
        @ViewBuilder statusSlot: () -> StatusSlot,
        @ViewBuilder utilitiesSlot: () -> UtilitiesSlot,
        @ViewBuilder secondarySlot: () -> SecondarySlot,
        @ViewBuilder primarySlot: () -> PrimarySlot,
        @ViewBuilder overflowMenu: () -> OverflowMenu,
        @ViewBuilder pinnedSubheader: () -> PinnedSubheader,
        @ViewBuilder content: () -> Content
    ) {
        self.moduleKey = moduleKey
        self.title = title
        self.layoutMode = layoutMode
        self.widthPolicy = widthPolicy
        self.overflowHelpText = overflowHelpText
        self.leadingIcon = leadingIcon()
        self.badgeSlot = badgeSlot()
        self.centerSlot = centerSlot()
        self.statusSlot = statusSlot()
        self.utilitiesSlot = utilitiesSlot()
        self.secondarySlot = secondarySlot()
        self.primarySlot = primarySlot()
        self.overflowMenu = overflowMenu()
        self.pinnedSubheader = pinnedSubheader()
        self.content = content()
    }

    private var hasCenterSlot: Bool {
        CenterSlot.self != EmptyView.self
    }

    private var hasActionSlots: Bool {
        UtilitiesSlot.self != EmptyView.self
            || SecondarySlot.self != EmptyView.self
            || PrimarySlot.self != EmptyView.self
            || hasOverflowMenu
    }

    private var hasOverflowMenu: Bool {
        OverflowMenu.self != EmptyView.self
    }

    private var hasPinnedSubheader: Bool {
        PinnedSubheader.self != EmptyView.self
    }

    public var body: some View {
        let isDark = colorScheme == .dark
        let increasedContrast = colorSchemeContrast == .increased
        let physicalHairlineHeight = 1.0 / max(1.0, displayScale)
        let contentTopInset: CGFloat = 4
        let headerBottomPadding: CGFloat = hasPinnedSubheader
            ? max(0, HimalayaPageMetrics.toolbarSpacing - contentTopInset)
            : max(0, HimalayaPageMetrics.sectionSpacing - contentTopInset)

        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: HimalayaPageMetrics.toolbarSpacing) {
                pageHeader

                if hasPinnedSubheader {
                    pinnedSubheader
                        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.horizontal, HimalayaPageMetrics.horizontalPadding)
            .padding(.top, HimalayaPageMetrics.topPadding)
            .padding(.bottom, headerBottomPadding)
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(HimalayaColor.borderSubtle(isDark, increasedContrast: increasedContrast))
                    .frame(height: physicalHairlineHeight)
                    .opacity(showScrollSeparator ? 1 : 0)
                    .allowsHitTesting(false)
                    .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: showScrollSeparator)
            }

            switch layoutMode {
            case .scrolling:
                let observer = scrollOffsetObserver
                let separatorBinding = $showScrollSeparator
                HimalayaScrollView(
                    .vertical,
                    indicators: .overlay,
                    onScrollOffsetChange: { @MainActor @Sendable offset in
                        let shouldShow = offset <= HimalayaPageMetrics.scrollSeparatorThreshold
                        if separatorBinding.wrappedValue != shouldShow {
                            separatorBinding.wrappedValue = shouldShow
                        }
                        observer?.report(offset: offset)
                    }
                ) {
                    VStack(alignment: .leading, spacing: HimalayaPageMetrics.sectionSpacing) {
                        content
                    }
                    .padding(.horizontal, HimalayaPageMetrics.horizontalPadding)
                    .padding(.top, contentTopInset)
                    .padding(.bottom, HimalayaPageMetrics.bottomPadding)
                    .frame(maxWidth: widthPolicy.maxWidth, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

            case .fillViewport:
                VStack(alignment: .leading, spacing: HimalayaPageMetrics.sectionSpacing) {
                    content
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
                .padding(.horizontal, HimalayaPageMetrics.horizontalPadding)
                .padding(.top, contentTopInset)
                .padding(.bottom, HimalayaPageMetrics.bottomPadding)
                .frame(maxWidth: widthPolicy.maxWidth, alignment: .leading)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(
            Color.clear
                .onGeometryChange(for: CGFloat.self) { proxy in
                    proxy.size.width
                } action: { outerWidth in
                    let width = max(0, outerWidth - HimalayaPageMetrics.horizontalPadding * 2)
                    guard width > 0 else { return }
                    let nextDensity: HimalayaHeaderDensity
                    if hasMeasuredHeaderWidth {
                        nextDensity = HimalayaHeaderDensity.classify(contentWidth: width, current: headerDensity)
                    } else {
                        hasMeasuredHeaderWidth = true
                        nextDensity = HimalayaHeaderDensity.classify(contentWidth: width)
                    }
                    if headerDensity != nextDensity {
                        headerDensity = nextDensity
                    }
                    if hasCenterSlot {
                        let nextPlacement = HimalayaCenterSlotPlacement.classify(
                            contentWidth: width,
                            current: centerSlotPlacement
                        )
                        if centerSlotPlacement != nextPlacement {
                            centerSlotPlacement = nextPlacement
                        }
                    }
                }
        )
        .onChange(of: moduleKey) { _, _ in
            if showScrollSeparator {
                showScrollSeparator = false
            }
        }
    }

    private var pageHeader: some View {
        let isDark = colorScheme == .dark
        let showStackedActionRow = headerDensity == .stacked && hasActionSlots
        let showInlineCenterSlot = hasCenterSlot && headerDensity == .inline && centerSlotPlacement.isInline
        let showSecondRowCenterSlot = hasCenterSlot && !showInlineCenterSlot

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                HStack(spacing: 10) {
                    leadingIcon
                        .frame(
                            width: HimalayaPageMetrics.headerIconSize,
                            height: HimalayaPageMetrics.headerIconSize
                        )

                    Text(title)
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(HimalayaColor.textPrimary(isDark))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .layoutPriority(2)
                        .accessibilityIdentifier("page.header.title.\(moduleKey)")
                        .smokeLayoutReport(.pageHeaderTitle(moduleKey), using: smokeLayoutProbe)

                    if BadgeSlot.self != EmptyView.self {
                        badgeSlot
                    }
                }
                .layoutPriority(1)

                Spacer(minLength: 8)

                if headerDensity == .inline {
                    if showInlineCenterSlot {
                        centerSlot
                            .layoutPriority(1)
                        Spacer(minLength: 8)
                    }
                    inlineTrailingCluster
                } else if headerDensity == .compact {
                    compactTrailingCluster
                } else if !hasActionSlots && StatusSlot.self != EmptyView.self {
                    statusSlot
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, minHeight: HimalayaHitTarget.minimum, alignment: .leading)

            if showSecondRowCenterSlot {
                HStack(spacing: 0) {
                    Spacer(minLength: 0)
                    centerSlot
                    Spacer(minLength: 0)
                }
                .frame(minWidth: 0, maxWidth: .infinity, minHeight: HimalayaHitTarget.minimum, alignment: .leading)
            }

            if showStackedActionRow {
                HStack(spacing: 8) {
                    if StatusSlot.self != EmptyView.self {
                        statusSlot
                    }
                    if hasOverflowMenu {
                        HimalayaIconMenuButton(systemImage: "ellipsis", helpText: overflowHelpText) {
                            overflowMenu
                        }
                    } else {
                        if UtilitiesSlot.self != EmptyView.self {
                            utilitiesSlot
                        }
                        if SecondarySlot.self != EmptyView.self {
                            secondarySlot
                        }
                    }
                    Spacer(minLength: 0)
                    if PrimarySlot.self != EmptyView.self {
                        primarySlot
                    }
                }
                .frame(minWidth: 0, maxWidth: .infinity, minHeight: HimalayaHitTarget.minimum, alignment: .leading)
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
    }

    private var inlineTrailingCluster: some View {
        HStack(spacing: 8) {
            if StatusSlot.self != EmptyView.self {
                statusSlot
            }
            if UtilitiesSlot.self != EmptyView.self {
                utilitiesSlot
            }
            if SecondarySlot.self != EmptyView.self {
                secondarySlot
            }
            if PrimarySlot.self != EmptyView.self {
                primarySlot
            }
        }
    }

    private var compactTrailingCluster: some View {
        HStack(spacing: 6) {
            if StatusSlot.self != EmptyView.self {
                statusSlot
            }
            if hasOverflowMenu {
                HimalayaIconMenuButton(systemImage: "ellipsis", helpText: overflowHelpText) {
                    overflowMenu
                }
            } else {
                if UtilitiesSlot.self != EmptyView.self {
                    utilitiesSlot
                }
                if SecondarySlot.self != EmptyView.self {
                    secondarySlot
                }
            }
            if PrimarySlot.self != EmptyView.self {
                primarySlot
            }
        }
    }
}

// MARK: - Ergonomic Convenience Initializers & Fluent Slot Modifiers (Zero Type Erasure)

extension HimalayaPageScaffold where CenterSlot == EmptyView {
    /// Backward-compatible initializer without `centerSlot`.
    public init(
        moduleKey: String,
        title: String,
        layoutMode: HimalayaPageLayoutMode = .scrolling,
        widthPolicy: HimalayaPageWidthPolicy = .reading,
        overflowHelpText: String = "More",
        @ViewBuilder leadingIcon: () -> LeadingIcon,
        @ViewBuilder badgeSlot: () -> BadgeSlot,
        @ViewBuilder statusSlot: () -> StatusSlot,
        @ViewBuilder utilitiesSlot: () -> UtilitiesSlot,
        @ViewBuilder secondarySlot: () -> SecondarySlot,
        @ViewBuilder primarySlot: () -> PrimarySlot,
        @ViewBuilder overflowMenu: () -> OverflowMenu,
        @ViewBuilder pinnedSubheader: () -> PinnedSubheader,
        @ViewBuilder content: () -> Content
    ) {
        self.init(
            moduleKey: moduleKey,
            title: title,
            layoutMode: layoutMode,
            widthPolicy: widthPolicy,
            overflowHelpText: overflowHelpText,
            leadingIcon: leadingIcon,
            badgeSlot: badgeSlot,
            centerSlot: { EmptyView() },
            statusSlot: statusSlot,
            utilitiesSlot: utilitiesSlot,
            secondarySlot: secondarySlot,
            primarySlot: primarySlot,
            overflowMenu: overflowMenu,
            pinnedSubheader: pinnedSubheader,
            content: content
        )
    }
}

extension HimalayaPageScaffold where CenterSlot == EmptyView, PinnedSubheader == EmptyView {
    /// Convenience initializer without `centerSlot` and `pinnedSubheader`.
    public init(
        moduleKey: String,
        title: String,
        layoutMode: HimalayaPageLayoutMode = .scrolling,
        widthPolicy: HimalayaPageWidthPolicy = .reading,
        overflowHelpText: String = "More",
        @ViewBuilder leadingIcon: () -> LeadingIcon,
        @ViewBuilder badgeSlot: () -> BadgeSlot,
        @ViewBuilder statusSlot: () -> StatusSlot,
        @ViewBuilder utilitiesSlot: () -> UtilitiesSlot,
        @ViewBuilder secondarySlot: () -> SecondarySlot,
        @ViewBuilder primarySlot: () -> PrimarySlot,
        @ViewBuilder overflowMenu: () -> OverflowMenu,
        @ViewBuilder content: () -> Content
    ) {
        self.init(
            moduleKey: moduleKey,
            title: title,
            layoutMode: layoutMode,
            widthPolicy: widthPolicy,
            overflowHelpText: overflowHelpText,
            leadingIcon: leadingIcon,
            badgeSlot: badgeSlot,
            centerSlot: { EmptyView() },
            statusSlot: statusSlot,
            utilitiesSlot: utilitiesSlot,
            secondarySlot: secondarySlot,
            primarySlot: primarySlot,
            overflowMenu: overflowMenu,
            pinnedSubheader: { EmptyView() },
            content: content
        )
    }
}

extension HimalayaPageScaffold where
    BadgeSlot == EmptyView,
    CenterSlot == EmptyView,
    StatusSlot == EmptyView,
    UtilitiesSlot == EmptyView,
    SecondarySlot == EmptyView,
    PrimarySlot == EmptyView,
    OverflowMenu == EmptyView,
    PinnedSubheader == EmptyView
{
    public init(
        moduleKey: String,
        title: String,
        layoutMode: HimalayaPageLayoutMode = .scrolling,
        widthPolicy: HimalayaPageWidthPolicy = .reading,
        @ViewBuilder leadingIcon: () -> LeadingIcon,
        @ViewBuilder content: () -> Content
    ) {
        self.init(
            moduleKey: moduleKey,
            title: title,
            layoutMode: layoutMode,
            widthPolicy: widthPolicy,
            overflowHelpText: "More",
            leadingIcon: leadingIcon,
            badgeSlot: { EmptyView() },
            centerSlot: { EmptyView() },
            statusSlot: { EmptyView() },
            utilitiesSlot: { EmptyView() },
            secondarySlot: { EmptyView() },
            primarySlot: { EmptyView() },
            overflowMenu: { EmptyView() },
            pinnedSubheader: { EmptyView() },
            content: content
        )
    }
}

extension HimalayaPageScaffold where
    BadgeSlot == EmptyView,
    CenterSlot == EmptyView,
    StatusSlot == EmptyView,
    UtilitiesSlot == EmptyView,
    SecondarySlot == EmptyView,
    PrimarySlot == EmptyView,
    OverflowMenu == EmptyView
{
    public init(
        moduleKey: String,
        title: String,
        layoutMode: HimalayaPageLayoutMode = .scrolling,
        widthPolicy: HimalayaPageWidthPolicy = .reading,
        @ViewBuilder leadingIcon: () -> LeadingIcon,
        @ViewBuilder pinnedSubheader: () -> PinnedSubheader,
        @ViewBuilder content: () -> Content
    ) {
        self.init(
            moduleKey: moduleKey,
            title: title,
            layoutMode: layoutMode,
            widthPolicy: widthPolicy,
            overflowHelpText: "More",
            leadingIcon: leadingIcon,
            badgeSlot: { EmptyView() },
            centerSlot: { EmptyView() },
            statusSlot: { EmptyView() },
            utilitiesSlot: { EmptyView() },
            secondarySlot: { EmptyView() },
            primarySlot: { EmptyView() },
            overflowMenu: { EmptyView() },
            pinnedSubheader: pinnedSubheader,
            content: content
        )
    }
}

public extension HimalayaPageScaffold {
    func headerBadge<NewBadge: View>(
        @ViewBuilder _ builder: () -> NewBadge
    ) -> HimalayaPageScaffold<LeadingIcon, NewBadge, CenterSlot, StatusSlot, UtilitiesSlot, SecondarySlot, PrimarySlot, OverflowMenu, PinnedSubheader, Content> {
        HimalayaPageScaffold<LeadingIcon, NewBadge, CenterSlot, StatusSlot, UtilitiesSlot, SecondarySlot, PrimarySlot, OverflowMenu, PinnedSubheader, Content>(
            moduleKey: moduleKey,
            title: title,
            layoutMode: layoutMode,
            widthPolicy: widthPolicy,
            overflowHelpText: overflowHelpText,
            leadingIcon: { leadingIcon },
            badgeSlot: builder,
            centerSlot: { centerSlot },
            statusSlot: { statusSlot },
            utilitiesSlot: { utilitiesSlot },
            secondarySlot: { secondarySlot },
            primarySlot: { primarySlot },
            overflowMenu: { overflowMenu },
            pinnedSubheader: { pinnedSubheader },
            content: { content }
        )
    }

    func headerCenter<NewCenter: View>(
        @ViewBuilder _ builder: () -> NewCenter
    ) -> HimalayaPageScaffold<LeadingIcon, BadgeSlot, NewCenter, StatusSlot, UtilitiesSlot, SecondarySlot, PrimarySlot, OverflowMenu, PinnedSubheader, Content> {
        HimalayaPageScaffold<LeadingIcon, BadgeSlot, NewCenter, StatusSlot, UtilitiesSlot, SecondarySlot, PrimarySlot, OverflowMenu, PinnedSubheader, Content>(
            moduleKey: moduleKey,
            title: title,
            layoutMode: layoutMode,
            widthPolicy: widthPolicy,
            overflowHelpText: overflowHelpText,
            leadingIcon: { leadingIcon },
            badgeSlot: { badgeSlot },
            centerSlot: builder,
            statusSlot: { statusSlot },
            utilitiesSlot: { utilitiesSlot },
            secondarySlot: { secondarySlot },
            primarySlot: { primarySlot },
            overflowMenu: { overflowMenu },
            pinnedSubheader: { pinnedSubheader },
            content: { content }
        )
    }

    func headerStatus<NewStatus: View>(
        @ViewBuilder _ builder: () -> NewStatus
    ) -> HimalayaPageScaffold<LeadingIcon, BadgeSlot, CenterSlot, NewStatus, UtilitiesSlot, SecondarySlot, PrimarySlot, OverflowMenu, PinnedSubheader, Content> {
        HimalayaPageScaffold<LeadingIcon, BadgeSlot, CenterSlot, NewStatus, UtilitiesSlot, SecondarySlot, PrimarySlot, OverflowMenu, PinnedSubheader, Content>(
            moduleKey: moduleKey,
            title: title,
            layoutMode: layoutMode,
            widthPolicy: widthPolicy,
            overflowHelpText: overflowHelpText,
            leadingIcon: { leadingIcon },
            badgeSlot: { badgeSlot },
            centerSlot: { centerSlot },
            statusSlot: builder,
            utilitiesSlot: { utilitiesSlot },
            secondarySlot: { secondarySlot },
            primarySlot: { primarySlot },
            overflowMenu: { overflowMenu },
            pinnedSubheader: { pinnedSubheader },
            content: { content }
        )
    }

    func headerUtilities<NewUtilities: View>(
        @ViewBuilder _ builder: () -> NewUtilities
    ) -> HimalayaPageScaffold<LeadingIcon, BadgeSlot, CenterSlot, StatusSlot, NewUtilities, SecondarySlot, PrimarySlot, OverflowMenu, PinnedSubheader, Content> {
        HimalayaPageScaffold<LeadingIcon, BadgeSlot, CenterSlot, StatusSlot, NewUtilities, SecondarySlot, PrimarySlot, OverflowMenu, PinnedSubheader, Content>(
            moduleKey: moduleKey,
            title: title,
            layoutMode: layoutMode,
            widthPolicy: widthPolicy,
            overflowHelpText: overflowHelpText,
            leadingIcon: { leadingIcon },
            badgeSlot: { badgeSlot },
            centerSlot: { centerSlot },
            statusSlot: { statusSlot },
            utilitiesSlot: builder,
            secondarySlot: { secondarySlot },
            primarySlot: { primarySlot },
            overflowMenu: { overflowMenu },
            pinnedSubheader: { pinnedSubheader },
            content: { content }
        )
    }

    func headerSecondary<NewSecondary: View>(
        @ViewBuilder _ builder: () -> NewSecondary
    ) -> HimalayaPageScaffold<LeadingIcon, BadgeSlot, CenterSlot, StatusSlot, UtilitiesSlot, NewSecondary, PrimarySlot, OverflowMenu, PinnedSubheader, Content> {
        HimalayaPageScaffold<LeadingIcon, BadgeSlot, CenterSlot, StatusSlot, UtilitiesSlot, NewSecondary, PrimarySlot, OverflowMenu, PinnedSubheader, Content>(
            moduleKey: moduleKey,
            title: title,
            layoutMode: layoutMode,
            widthPolicy: widthPolicy,
            overflowHelpText: overflowHelpText,
            leadingIcon: { leadingIcon },
            badgeSlot: { badgeSlot },
            centerSlot: { centerSlot },
            statusSlot: { statusSlot },
            utilitiesSlot: { utilitiesSlot },
            secondarySlot: builder,
            primarySlot: { primarySlot },
            overflowMenu: { overflowMenu },
            pinnedSubheader: { pinnedSubheader },
            content: { content }
        )
    }

    func headerPrimary<NewPrimary: View>(
        @ViewBuilder _ builder: () -> NewPrimary
    ) -> HimalayaPageScaffold<LeadingIcon, BadgeSlot, CenterSlot, StatusSlot, UtilitiesSlot, SecondarySlot, NewPrimary, OverflowMenu, PinnedSubheader, Content> {
        HimalayaPageScaffold<LeadingIcon, BadgeSlot, CenterSlot, StatusSlot, UtilitiesSlot, SecondarySlot, NewPrimary, OverflowMenu, PinnedSubheader, Content>(
            moduleKey: moduleKey,
            title: title,
            layoutMode: layoutMode,
            widthPolicy: widthPolicy,
            overflowHelpText: overflowHelpText,
            leadingIcon: { leadingIcon },
            badgeSlot: { badgeSlot },
            centerSlot: { centerSlot },
            statusSlot: { statusSlot },
            utilitiesSlot: { utilitiesSlot },
            secondarySlot: { secondarySlot },
            primarySlot: builder,
            overflowMenu: { overflowMenu },
            pinnedSubheader: { pinnedSubheader },
            content: { content }
        )
    }

    func headerOverflowMenu<NewOverflow: View>(
        helpText: String,
        @ViewBuilder _ builder: () -> NewOverflow
    ) -> HimalayaPageScaffold<LeadingIcon, BadgeSlot, CenterSlot, StatusSlot, UtilitiesSlot, SecondarySlot, PrimarySlot, NewOverflow, PinnedSubheader, Content> {
        HimalayaPageScaffold<LeadingIcon, BadgeSlot, CenterSlot, StatusSlot, UtilitiesSlot, SecondarySlot, PrimarySlot, NewOverflow, PinnedSubheader, Content>(
            moduleKey: moduleKey,
            title: title,
            layoutMode: layoutMode,
            widthPolicy: widthPolicy,
            overflowHelpText: helpText,
            leadingIcon: { leadingIcon },
            badgeSlot: { badgeSlot },
            centerSlot: { centerSlot },
            statusSlot: { statusSlot },
            utilitiesSlot: { utilitiesSlot },
            secondarySlot: { secondarySlot },
            primarySlot: { primarySlot },
            overflowMenu: builder,
            pinnedSubheader: { pinnedSubheader },
            content: { content }
        )
    }

    func pinnedSubheader<NewSubheader: View>(
        @ViewBuilder _ builder: () -> NewSubheader
    ) -> HimalayaPageScaffold<LeadingIcon, BadgeSlot, CenterSlot, StatusSlot, UtilitiesSlot, SecondarySlot, PrimarySlot, OverflowMenu, NewSubheader, Content> {
        HimalayaPageScaffold<LeadingIcon, BadgeSlot, CenterSlot, StatusSlot, UtilitiesSlot, SecondarySlot, PrimarySlot, OverflowMenu, NewSubheader, Content>(
            moduleKey: moduleKey,
            title: title,
            layoutMode: layoutMode,
            widthPolicy: widthPolicy,
            overflowHelpText: overflowHelpText,
            leadingIcon: { leadingIcon },
            badgeSlot: { badgeSlot },
            centerSlot: { centerSlot },
            statusSlot: { statusSlot },
            utilitiesSlot: { utilitiesSlot },
            secondarySlot: { secondarySlot },
            primarySlot: { primarySlot },
            overflowMenu: { overflowMenu },
            pinnedSubheader: builder,
            content: { content }
        )
    }
}

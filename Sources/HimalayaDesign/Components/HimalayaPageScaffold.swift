public import SwiftUI

// MARK: - Unified Page Scaffold Metrics & Responsive Header Density

public enum HimalayaPageMetrics {
    public static let readingMaxWidth: CGFloat = 760
    public static let maxContentWidth: CGFloat = readingMaxWidth
    public static let horizontalPadding: CGFloat = 28
    public static let topPadding: CGFloat = 18
    public static let bottomPadding: CGFloat = 24
    public static let sectionSpacing: CGFloat = 18
    public static let headerIconSize: CGFloat = 20
    public static let inlineBreakpoint: CGFloat = 560
    public static let compactBreakpoint: CGFloat = 440
}

/// Content width semantics shared by `HimalayaPageScaffold`.
/// All workspace modules share a unified leading anchor (`28pt` from the sidebar divider).
public enum HimalayaPageWidthPolicy: Sendable, Equatable {
    /// Form and settings pages: left-anchored at `760pt` max width so label-to-control eye travel stays short.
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
    /// Wraps page header and body inside `HimalayaScrollView` and reports vertical scroll offset.
    case scrolling
    /// Fills remaining viewport height without an outer scroll view (for AppKit virtualized tables like Logs).
    case fillViewport
}

/// Deterministic 3-tier header density driven by `.onGeometryChange` (never dynamic multi-pass layout).
public enum HimalayaHeaderDensity: Sendable, Equatable {
    case inline
    case compact
    case stacked

    public static func classify(contentWidth: CGFloat) -> HimalayaHeaderDensity {
        if contentWidth >= HimalayaPageMetrics.inlineBreakpoint {
            return .inline
        }
        if contentWidth >= HimalayaPageMetrics.compactBreakpoint {
            return .compact
        }
        return .stacked
    }
}

// MARK: - Unified Page Scaffold (One-Way Dependency: Never Imports HimalayaApp)

/// Authoritative page shell shared by all 5 workspace modules.
/// Guarantees unified left-anchored alignment (`28pt` horizontal margins, zero cross-page title drift),
/// explicit `.reading` (`760pt`) vs `.workbench` (full width) width semantics, deterministic 3-tier narrow-window
/// degradation, zero-displacement header slot heights, scroll-edge cover reporting, and `--gui-smoke` title probes.
public struct HimalayaPageScaffold<
    LeadingIcon: View,
    BadgeSlot: View,
    StatusSlot: View,
    UtilitiesSlot: View,
    SecondarySlot: View,
    PrimarySlot: View,
    OverflowMenu: View,
    Content: View
>: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.smokeLayoutProbe) private var smokeLayoutProbe
    @Environment(\.himalayaScrollOffsetObserver) private var scrollOffsetObserver

    public let moduleKey: String
    public let title: String
    public let layoutMode: HimalayaPageLayoutMode
    public let widthPolicy: HimalayaPageWidthPolicy
    public let reserveStackedActionRow: Bool
    public let overflowHelpText: String

    private let leadingIcon: LeadingIcon
    private let badgeSlot: BadgeSlot
    private let statusSlot: StatusSlot
    private let utilitiesSlot: UtilitiesSlot
    private let secondarySlot: SecondarySlot
    private let primarySlot: PrimarySlot
    private let overflowMenu: OverflowMenu
    private let content: Content

    @State private var headerDensity: HimalayaHeaderDensity = .inline

    public init(
        moduleKey: String,
        title: String,
        layoutMode: HimalayaPageLayoutMode = .scrolling,
        widthPolicy: HimalayaPageWidthPolicy = .reading,
        reserveStackedActionRow: Bool = false,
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
        self.moduleKey = moduleKey
        self.title = title
        self.layoutMode = layoutMode
        self.widthPolicy = widthPolicy
        self.reserveStackedActionRow = reserveStackedActionRow
        self.overflowHelpText = overflowHelpText
        self.leadingIcon = leadingIcon()
        self.badgeSlot = badgeSlot()
        self.statusSlot = statusSlot()
        self.utilitiesSlot = utilitiesSlot()
        self.secondarySlot = secondarySlot()
        self.primarySlot = primarySlot()
        self.overflowMenu = overflowMenu()
        self.content = content()
    }

    private var hasTrailingSlots: Bool {
        StatusSlot.self != EmptyView.self
            || UtilitiesSlot.self != EmptyView.self
            || SecondarySlot.self != EmptyView.self
            || PrimarySlot.self != EmptyView.self
    }

    private var hasOverflowMenu: Bool {
        OverflowMenu.self != EmptyView.self
    }

    public var body: some View {
        switch layoutMode {
        case .scrolling:
            let observer = scrollOffsetObserver
            HimalayaScrollView(
                .vertical,
                indicators: .overlay,
                onScrollOffsetChange: observer.map { obs in
                    { @MainActor @Sendable offset in
                        obs.report(offset: offset)
                    }
                }
            ) {
                VStack(alignment: .leading, spacing: HimalayaPageMetrics.sectionSpacing) {
                    pageHeader
                    content
                }
                .padding(.horizontal, HimalayaPageMetrics.horizontalPadding)
                .padding(.top, HimalayaPageMetrics.topPadding)
                .padding(.bottom, HimalayaPageMetrics.bottomPadding)
                .frame(maxWidth: widthPolicy.maxWidth, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        case .fillViewport:
            VStack(alignment: .leading, spacing: HimalayaPageMetrics.sectionSpacing) {
                pageHeader
                content
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            .padding(.horizontal, HimalayaPageMetrics.horizontalPadding)
            .padding(.top, HimalayaPageMetrics.topPadding)
            .padding(.bottom, HimalayaPageMetrics.bottomPadding)
            .frame(maxWidth: widthPolicy.maxWidth, alignment: .leading)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    private var pageHeader: some View {
        let isDark = colorScheme == .dark
        let showStackedActionRow = headerDensity == .stacked && (hasTrailingSlots || reserveStackedActionRow)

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
                    inlineTrailingCluster
                } else if headerDensity == .compact {
                    compactTrailingCluster
                }
            }
            .frame(maxWidth: .infinity, minHeight: HimalayaHitTarget.minimum, alignment: .leading)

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
                .frame(maxWidth: .infinity, minHeight: HimalayaHitTarget.minimum, alignment: .leading)
                .frame(height: HimalayaHitTarget.minimum, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { width in
            guard width > 0 else { return }
            let nextDensity = HimalayaHeaderDensity.classify(contentWidth: width)
            if headerDensity != nextDensity {
                headerDensity = nextDensity
            }
        }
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

// MARK: - Ergonomic Convenience Initializer & Fluent Slot Modifiers (Zero Type Erasure)

extension HimalayaPageScaffold where
    BadgeSlot == EmptyView,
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
        reserveStackedActionRow: Bool = false,
        @ViewBuilder leadingIcon: () -> LeadingIcon,
        @ViewBuilder content: () -> Content
    ) {
        self.init(
            moduleKey: moduleKey,
            title: title,
            layoutMode: layoutMode,
            widthPolicy: widthPolicy,
            reserveStackedActionRow: reserveStackedActionRow,
            overflowHelpText: "More",
            leadingIcon: leadingIcon,
            badgeSlot: { EmptyView() },
            statusSlot: { EmptyView() },
            utilitiesSlot: { EmptyView() },
            secondarySlot: { EmptyView() },
            primarySlot: { EmptyView() },
            overflowMenu: { EmptyView() },
            content: content
        )
    }
}

public extension HimalayaPageScaffold {
    func headerBadge<NewBadge: View>(
        @ViewBuilder _ builder: () -> NewBadge
    ) -> HimalayaPageScaffold<LeadingIcon, NewBadge, StatusSlot, UtilitiesSlot, SecondarySlot, PrimarySlot, OverflowMenu, Content> {
        HimalayaPageScaffold<LeadingIcon, NewBadge, StatusSlot, UtilitiesSlot, SecondarySlot, PrimarySlot, OverflowMenu, Content>(
            moduleKey: moduleKey,
            title: title,
            layoutMode: layoutMode,
            widthPolicy: widthPolicy,
            reserveStackedActionRow: reserveStackedActionRow,
            overflowHelpText: overflowHelpText,
            leadingIcon: { leadingIcon },
            badgeSlot: builder,
            statusSlot: { statusSlot },
            utilitiesSlot: { utilitiesSlot },
            secondarySlot: { secondarySlot },
            primarySlot: { primarySlot },
            overflowMenu: { overflowMenu },
            content: { content }
        )
    }

    func headerStatus<NewStatus: View>(
        @ViewBuilder _ builder: () -> NewStatus
    ) -> HimalayaPageScaffold<LeadingIcon, BadgeSlot, NewStatus, UtilitiesSlot, SecondarySlot, PrimarySlot, OverflowMenu, Content> {
        HimalayaPageScaffold<LeadingIcon, BadgeSlot, NewStatus, UtilitiesSlot, SecondarySlot, PrimarySlot, OverflowMenu, Content>(
            moduleKey: moduleKey,
            title: title,
            layoutMode: layoutMode,
            widthPolicy: widthPolicy,
            reserveStackedActionRow: reserveStackedActionRow,
            overflowHelpText: overflowHelpText,
            leadingIcon: { leadingIcon },
            badgeSlot: { badgeSlot },
            statusSlot: builder,
            utilitiesSlot: { utilitiesSlot },
            secondarySlot: { secondarySlot },
            primarySlot: { primarySlot },
            overflowMenu: { overflowMenu },
            content: { content }
        )
    }

    func headerUtilities<NewUtilities: View>(
        @ViewBuilder _ builder: () -> NewUtilities
    ) -> HimalayaPageScaffold<LeadingIcon, BadgeSlot, StatusSlot, NewUtilities, SecondarySlot, PrimarySlot, OverflowMenu, Content> {
        HimalayaPageScaffold<LeadingIcon, BadgeSlot, StatusSlot, NewUtilities, SecondarySlot, PrimarySlot, OverflowMenu, Content>(
            moduleKey: moduleKey,
            title: title,
            layoutMode: layoutMode,
            widthPolicy: widthPolicy,
            reserveStackedActionRow: reserveStackedActionRow,
            overflowHelpText: overflowHelpText,
            leadingIcon: { leadingIcon },
            badgeSlot: { badgeSlot },
            statusSlot: { statusSlot },
            utilitiesSlot: builder,
            secondarySlot: { secondarySlot },
            primarySlot: { primarySlot },
            overflowMenu: { overflowMenu },
            content: { content }
        )
    }

    func headerSecondary<NewSecondary: View>(
        @ViewBuilder _ builder: () -> NewSecondary
    ) -> HimalayaPageScaffold<LeadingIcon, BadgeSlot, StatusSlot, UtilitiesSlot, NewSecondary, PrimarySlot, OverflowMenu, Content> {
        HimalayaPageScaffold<LeadingIcon, BadgeSlot, StatusSlot, UtilitiesSlot, NewSecondary, PrimarySlot, OverflowMenu, Content>(
            moduleKey: moduleKey,
            title: title,
            layoutMode: layoutMode,
            widthPolicy: widthPolicy,
            reserveStackedActionRow: reserveStackedActionRow,
            overflowHelpText: overflowHelpText,
            leadingIcon: { leadingIcon },
            badgeSlot: { badgeSlot },
            statusSlot: { statusSlot },
            utilitiesSlot: { utilitiesSlot },
            secondarySlot: builder,
            primarySlot: { primarySlot },
            overflowMenu: { overflowMenu },
            content: { content }
        )
    }

    func headerPrimary<NewPrimary: View>(
        @ViewBuilder _ builder: () -> NewPrimary
    ) -> HimalayaPageScaffold<LeadingIcon, BadgeSlot, StatusSlot, UtilitiesSlot, SecondarySlot, NewPrimary, OverflowMenu, Content> {
        HimalayaPageScaffold<LeadingIcon, BadgeSlot, StatusSlot, UtilitiesSlot, SecondarySlot, NewPrimary, OverflowMenu, Content>(
            moduleKey: moduleKey,
            title: title,
            layoutMode: layoutMode,
            widthPolicy: widthPolicy,
            reserveStackedActionRow: reserveStackedActionRow,
            overflowHelpText: overflowHelpText,
            leadingIcon: { leadingIcon },
            badgeSlot: { badgeSlot },
            statusSlot: { statusSlot },
            utilitiesSlot: { utilitiesSlot },
            secondarySlot: { secondarySlot },
            primarySlot: builder,
            overflowMenu: { overflowMenu },
            content: { content }
        )
    }

    func headerOverflowMenu<NewOverflow: View>(
        helpText: String,
        @ViewBuilder _ builder: () -> NewOverflow
    ) -> HimalayaPageScaffold<LeadingIcon, BadgeSlot, StatusSlot, UtilitiesSlot, SecondarySlot, PrimarySlot, NewOverflow, Content> {
        HimalayaPageScaffold<LeadingIcon, BadgeSlot, StatusSlot, UtilitiesSlot, SecondarySlot, PrimarySlot, NewOverflow, Content>(
            moduleKey: moduleKey,
            title: title,
            layoutMode: layoutMode,
            widthPolicy: widthPolicy,
            reserveStackedActionRow: reserveStackedActionRow,
            overflowHelpText: helpText,
            leadingIcon: { leadingIcon },
            badgeSlot: { badgeSlot },
            statusSlot: { statusSlot },
            utilitiesSlot: { utilitiesSlot },
            secondarySlot: { secondarySlot },
            primarySlot: { primarySlot },
            overflowMenu: builder,
            content: { content }
        )
    }
}

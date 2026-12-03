import Foundation
import HimalayaCore
import HimalayaDesign
import SwiftUI

// MARK: - Main Usage Workspace Module View

public struct UsageModuleView: View {
    @Bindable public var viewModel: UsageViewModel
    public let l10n: L10n

    @Environment(\.controlActiveState) private var controlActiveState

    public init(viewModel: UsageViewModel, l10n: L10n) {
        self.viewModel = viewModel
        self.l10n = l10n
    }

    public var body: some View {
        let layoutMode: HimalayaPageLayoutMode = viewModel.activeTab == .requests ? .fillViewport : .scrolling

        HimalayaPageScaffold(
            moduleKey: WorkspaceModuleID.usage.rawValue,
            title: l10n.moduleUsage,
            layoutMode: layoutMode
        ) {
            WorkspaceModuleIconView(moduleID: .usage, size: 20)
        } content: {
            VStack(alignment: .leading, spacing: HimalayaPageMetrics.sectionSpacing) {
                UsageControlBarSectionView(viewModel: viewModel, l10n: l10n)

                UsagePermissionGuideContainerView(viewModel: viewModel, l10n: l10n)

                UsageHeroMetricStripSection(viewModel: viewModel, l10n: l10n)

                UsageModelsTableContainerView(viewModel: viewModel, l10n: l10n)

                UsageScanErrorCardContainerView(viewModel: viewModel, l10n: l10n)
            }
            .frame(maxWidth: .infinity, maxHeight: layoutMode == .fillViewport ? .infinity : nil, alignment: .topLeading)
        }
        .headerBadge {
            UsageOfflineSnapshotBadgeContainer(viewModel: viewModel, l10n: l10n)
        }
        .headerUtilities {
            HStack(spacing: 6) {
                UsageRefreshIntervalMenuView(viewModel: viewModel, l10n: l10n)
                UsageMethodologyHelpTrigger(l10n: l10n)
            }
        }
        .headerSecondary {
            UsageHeaderRescanButtonView(viewModel: viewModel, l10n: l10n)
        }
        .headerOverflowMenu(helpText: l10n.moreActions) {
            UsageHeaderOverflowMenuContent(viewModel: viewModel, l10n: l10n)
        }
        .sheet(item: $viewModel.inspectedRequestKey) { _ in
            UsageRequestDetailSheetHost(viewModel: viewModel, l10n: l10n)
        }
        .onAppear {
            viewModel.setWindowActive(controlActiveState != .inactive)
            viewModel.setVisible(true)
        }
        .onDisappear {
            viewModel.setVisible(false)
        }
        .onChange(of: controlActiveState) { _, newState in
            viewModel.setWindowActive(newState != .inactive)
        }
    }
}

private struct UsageRequestDetailSheetHost: View {
    let viewModel: UsageViewModel
    let l10n: L10n

    var body: some View {
        if let record = viewModel.inspectedRequest {
            UsageRequestDetailSheet(
                record: record,
                l10n: l10n,
                onCopyField: { value, toast in
                    viewModel.copyRequestField(value, toastMessage: toast)
                },
                onCopyJSON: { rec in
                    viewModel.copyRequestJSON(rec, l10n: l10n)
                },
                onClose: {
                    viewModel.dismissRequestDetail()
                }
            )
        }
    }
}

private struct UsageRefreshIntervalOptionItem: Identifiable, Sendable, Equatable {
    var id: UsageRefreshInterval { interval }
    let interval: UsageRefreshInterval
    let label: String
    let isSelected: Bool

    nonisolated init(interval: UsageRefreshInterval, label: String, isSelected: Bool) {
        self.interval = interval
        self.label = label
        self.isSelected = isSelected
    }
}

private struct UsageRefreshIntervalMenuItemButton: View {
    let item: UsageRefreshIntervalOptionItem
    let onSelect: @MainActor @Sendable (UsageRefreshInterval) -> Void

    nonisolated init(
        item: UsageRefreshIntervalOptionItem,
        onSelect: @escaping @MainActor @Sendable (UsageRefreshInterval) -> Void
    ) {
        self.item = item
        self.onSelect = onSelect
    }

    var body: some View {
        Button {
            onSelect(item.interval)
        } label: {
            if item.isSelected {
                Label(item.label, systemImage: "checkmark")
            } else {
                Text(item.label)
            }
        }
    }
}

private struct UsageRefreshIntervalMenuView: View {
    let viewModel: UsageViewModel
    let l10n: L10n

    var body: some View {
        let current = viewModel.refreshInterval
        let items = UsageRefreshInterval.allCases.map { interval in
            UsageRefreshIntervalOptionItem(
                interval: interval,
                label: l10n.usageRefreshIntervalOptionLabel(interval),
                isSelected: interval == current
            )
        }
        let onSelect: @MainActor @Sendable (UsageRefreshInterval) -> Void = { interval in
            viewModel.selectRefreshInterval(interval)
        }

        HimalayaMenuButton(l10n.usageRefreshIntervalLabel(current)) {
            ForEach(items) { @Sendable item in
                UsageRefreshIntervalMenuItemButton(item: item, onSelect: onSelect)
            }
        }
        .frame(minWidth: 74)
        .help(l10n.usageRefreshIntervalHelp)
    }
}

private struct UsageHeaderOverflowMenuContent: View {
    let viewModel: UsageViewModel
    let l10n: L10n

    var body: some View {
        let current = viewModel.refreshInterval
        let items = UsageRefreshInterval.allCases.map { interval in
            UsageRefreshIntervalOptionItem(
                interval: interval,
                label: l10n.usageRefreshIntervalOptionLabel(interval),
                isSelected: interval == current
            )
        }
        let onSelect: @MainActor @Sendable (UsageRefreshInterval) -> Void = { interval in
            viewModel.selectRefreshInterval(interval)
        }

        Button(l10n.rescan) {
            viewModel.manualRescan()
        }
        .disabled(viewModel.isScanning)

        Menu(l10n.usageRefreshIntervalHelp) {
            ForEach(items) { @Sendable item in
                UsageRefreshIntervalMenuItemButton(item: item, onSelect: onSelect)
            }
        }
    }
}

// MARK: - Narrowly Scoped Header Slot Containers (@Observable-Isolated)

private struct UsageOfflineSnapshotBadgeContainer: View {
    let viewModel: UsageViewModel
    let l10n: L10n

    var body: some View {
        if viewModel.isOfflineSnapshotDegraded {
            HimalayaOfflineSnapshotBadge(
                viewModel.offlineSnapshotBadgeText(l10n: l10n),
                helpText: l10n.usageOfflineSnapshotHelp
            )
        }
    }
}

private struct UsageHeaderRescanButtonView: View {
    let viewModel: UsageViewModel
    let l10n: L10n

    var body: some View {
        HimalayaSecondaryButton(
            l10n.rescan,
            systemImage: "arrow.clockwise",
            isLoading: viewModel.isScanning,
            isConfirmed: viewModel.isScanConfirmed
        ) {
            viewModel.manualRescan()
        }
    }
}

private struct UsageMethodologyHelpTrigger: View {
    let l10n: L10n

    @Environment(\.himalayaTheme) private var theme

    var body: some View {
        HimalayaHelpPopoverTrigger(
            accessibilityLabel: l10n.usageMethodologyTitle,
            helpText: l10n.usageMethodologyTitle,
            arrowEdge: .bottom,
            preferDarkPopover: true
        ) {
            UsageMethodologyPopoverCard(l10n: l10n, accent: theme.accent)
        }
    }
}

// MARK: - Time Range & Pricing Control Strip

private struct UsageControlBarSectionView: View {
    @Bindable var viewModel: UsageViewModel
    let l10n: L10n

    var body: some View {
        let timeRangeOptions: [HimalayaSegmentedOption<UsageTimeRange>] = [
            HimalayaSegmentedOption(.day24h, title: l10n.usageRange24H),
            HimalayaSegmentedOption(.days7, title: l10n.usageRange7D),
            HimalayaSegmentedOption(.days30, title: l10n.usageRange30D),
            HimalayaSegmentedOption(.all, title: l10n.usageRangeAll)
        ]

        HStack(spacing: 8) {
            HimalayaSegmentedControl(
                options: timeRangeOptions,
                selection: $viewModel.selectedTimeRange
            )

            Spacer(minLength: 8)

            UsagePricingControlsClusterView(viewModel: viewModel, l10n: l10n)
        }
    }
}

private struct UsagePricingControlsClusterView: View {
    let viewModel: UsageViewModel
    let l10n: L10n

    var body: some View {
        HStack(spacing: 8) {
            HimalayaBadge(
                viewModel.pricingStatusPillText(l10n: l10n),
                tone: Self.badgeTone(for: viewModel.pricingBadgeTone),
                leading: .dot(viewModel.pricingBadgeTone),
                isLoading: viewModel.isRefreshingPrices,
                monospaced: true
            )
            .help(viewModel.pricingStatusTooltip(l10n: l10n))

            HimalayaSecondaryButton(
                l10n.usageRefreshPrices,
                systemImage: "arrow.triangle.2.circlepath",
                isLoading: viewModel.isRefreshingPrices,
                isConfirmed: viewModel.isPricingRefreshConfirmed
            ) {
                viewModel.manualRefreshPrices()
            }
        }
    }

    private static func badgeTone(for dotTone: StatusDotTone) -> HimalayaBadgeTone {
        switch dotTone {
        case .green: return .green
        case .amber: return .amber
        case .red: return .red
        case .neutral: return .neutral
        }
    }
}

// MARK: - Full Disk Access Permission Guidance & Standardized Error Card

private struct UsagePermissionGuideContainerView: View {
    let viewModel: UsageViewModel
    let l10n: L10n

    var body: some View {
        if viewModel.isPermissionDenied {
            HimalayaPermissionGuideView(
                title: l10n.usageFdaTitle,
                subtitle: l10n.usageFdaSubtitle,
                steps: [
                    l10n.usageFdaStep1,
                    l10n.usageFdaStep2,
                    l10n.usageFdaStep3
                ],
                openSettingsTitle: l10n.usageFdaOpenSettings,
                revealAppTitle: l10n.usageFdaRevealApp,
                recheckTitle: l10n.usageFdaRecheck,
                isRechecking: viewModel.isScanning,
                onRecheck: {
                    viewModel.manualRescan()
                }
            )
        }
    }
}

private struct UsageScanErrorCardContainerView: View {
    let viewModel: UsageViewModel
    let l10n: L10n

    var body: some View {
        if let kind = viewModel.telemetryMachine.errorKind, kind != .permissionDenied {
            HimalayaErrorCardView(
                title: l10n.usageScanErrorTitle(kind),
                summary: viewModel.lastScanErrorMessage ?? l10n.usageScanErrorTitle(kind),
                details: viewModel.lastScanErrorMessage,
                showDetailsLabel: l10n.showDetails,
                hideDetailsLabel: l10n.hideDetails,
                copyHelpText: l10n.copyError,
                retryTitle: l10n.retry,
                isRetrying: viewModel.isScanning,
                onRetry: {
                    viewModel.manualRescan()
                }
            )
        }
    }
}

// MARK: - Progressive Disclosure: Telemetry & Pricing Methodology Popover Card

private struct UsageMethodologyPopoverCard: View {
    let l10n: L10n
    let accent: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Circle()
                    .fill(accent)
                    .frame(width: 7, height: 7)
                Text(l10n.usageMethodologyTitle)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(Color.white)
            }

            VStack(alignment: .leading, spacing: 8) {
                UsageMethodologyItem(
                    title: l10n.usageMethodologyDecodeTitle,
                    detail: l10n.usageMethodologyDecodeDetail
                )
                UsageMethodologyItem(
                    title: l10n.usageMethodologyTTFTTitle,
                    detail: l10n.usageMethodologyTTFTDetail
                )
                UsageMethodologyItem(
                    title: l10n.usageMethodologyCacheTitle,
                    detail: l10n.usageMethodologyCacheDetail
                )
            }

            Rectangle()
                .fill(Color.white.opacity(0.10))
                .frame(height: 1)

            HStack(alignment: .top, spacing: 6) {
                HimalayaIcon("lock.shield", size: 11)
                    .foregroundStyle(Color(red: 0.251, green: 0.788, blue: 0.518))
                    .padding(.top, 1)
                    .accessibilityHidden(true)
                Text(l10n.usageMethodologyPrivacyDetail)
                    .font(.system(size: 11))
                    .foregroundStyle(Color.white.opacity(0.74))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .frame(width: 284)
        .background(Color(red: 0.085, green: 0.095, blue: 0.120))
        .preferredColorScheme(.dark)
    }
}

private struct UsageMethodologyItem: View {
    let title: String
    let detail: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(Color.white.opacity(0.92))
            Text(detail)
                .font(.system(size: 11))
                .foregroundStyle(Color.white.opacity(0.70))
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: - 4-Metric Flat Hairline Hero Strip

private struct UsageHeroMetricStripSection: View {
    let viewModel: UsageViewModel
    let l10n: L10n

    var body: some View {
        UsageHeroMetricStripView(metrics: viewModel.heroMetrics, l10n: l10n)
            .equatable()
    }
}

private struct UsageHeroMetricStripView: View, Equatable {
    let metrics: UsageHeroMetricSnapshot
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    nonisolated static func == (lhs: UsageHeroMetricStripView, rhs: UsageHeroMetricStripView) -> Bool {
        lhs.metrics == rhs.metrics && lhs.l10n.lang == rhs.l10n.lang
    }

    var body: some View {
        let isDark = colorScheme == .dark
        let cacheTone = UsageCacheTone.classify(metrics.overallCacheHitRate)
        let cacheValueColor = UsageColorStyle.cacheColor(for: cacheTone, isDark: isDark)
        let cacheToneLabel: String = switch cacheTone {
        case .warm: l10n.usageCacheWarm
        case .partial: l10n.usageCachePartial
        case .cold: l10n.usageCacheCold
        case .unavailable: "—"
        }

        let inCompact = UsageViewModel.formatCompactTokens(metrics.totalInputTokens)
        let outCompact = UsageViewModel.formatCompactTokens(metrics.totalOutputTokens)
        let cacheCompact = UsageViewModel.formatCompactTokens(metrics.totalCacheReadTokens)

        let costSecondary: String = if metrics.hasUnpricedTurns {
            "\(metrics.totalRequests) \(l10n.usageRequestsShort) · +\(metrics.unpricedRequests) \(l10n.usageUnpricedShort)"
        } else {
            "\(metrics.totalRequests) \(l10n.usageRequestsShort)"
        }

        let cacheSecondary: String = if metrics.overallCacheHitRate != nil {
            "\(cacheToneLabel) · \(cacheCompact)"
        } else {
            "—"
        }

        let ttftText = UsageViewModel.formatLatencyMs(metrics.medianTTFTMs)
        let speedSecondary = metrics.medianTTFTMs != nil ? "TTFT \(ttftText)" : "TTFT —"

        let tokenTooltip = "\(l10n.usageDetailInput): \(UsageViewModel.formatExactInteger(metrics.totalInputTokens)) · \(l10n.usageDetailOutput): \(UsageViewModel.formatExactInteger(metrics.totalOutputTokens)) · \(l10n.usageDetailCacheRead): \(UsageViewModel.formatExactInteger(metrics.totalCacheReadTokens))"

        ConcentricCard {
            HStack(spacing: 0) {
                UsageHeroMetricCell(
                    label: l10n.usageMetricCost,
                    primaryValue: UsageViewModel.formatCostUSD(metrics.totalCostUSD),
                    primaryUnit: nil,
                    primaryColor: HimalayaColor.textPrimary(isDark),
                    secondaryValue: costSecondary,
                    secondaryColor: metrics.hasUnpricedTurns
                        ? HimalayaColor.statusAmber(isDark)
                        : HimalayaColor.textTertiary(isDark),
                    isDark: isDark,
                    reduceMotion: reduceMotion
                )

                UsageVerticalHairline(isDark: isDark)

                UsageHeroMetricCell(
                    label: l10n.usageMetricTokens,
                    primaryValue: UsageViewModel.formatCompactTokens(metrics.totalTokens),
                    primaryUnit: nil,
                    primaryColor: HimalayaColor.textPrimary(isDark),
                    secondaryValue: "\(inCompact) / \(outCompact) / \(cacheCompact)",
                    secondaryColor: HimalayaColor.textTertiary(isDark),
                    isDark: isDark,
                    reduceMotion: reduceMotion
                )
                .help(tokenTooltip)

                UsageVerticalHairline(isDark: isDark)

                UsageHeroMetricCell(
                    label: l10n.usageMetricCacheHit,
                    primaryValue: UsageViewModel.formatCacheHitRate(metrics.overallCacheHitRate),
                    primaryUnit: nil,
                    primaryColor: cacheValueColor,
                    secondaryValue: cacheSecondary,
                    secondaryColor: HimalayaColor.textTertiary(isDark),
                    isDark: isDark,
                    reduceMotion: reduceMotion
                )

                UsageVerticalHairline(isDark: isDark)

                UsageHeroMetricCell(
                    label: l10n.usageMetricSpeed,
                    primaryValue: UsageViewModel.formatSpeedNumber(metrics.weightedDecodeTokensPerSecond),
                    primaryUnit: metrics.weightedDecodeTokensPerSecond != nil ? "tok/s" : nil,
                    primaryColor: HimalayaColor.textPrimary(isDark),
                    secondaryValue: speedSecondary,
                    secondaryColor: HimalayaColor.textTertiary(isDark),
                    isDark: isDark,
                    reduceMotion: reduceMotion
                )
            }
            .padding(.vertical, 6)
        }
    }
}

private struct UsageHeroMetricCell: View {
    let label: String
    let primaryValue: String
    let primaryUnit: String?
    let primaryColor: Color
    let secondaryValue: String
    let secondaryColor: Color
    let isDark: Bool
    let reduceMotion: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(HimalayaColor.textSecondary(isDark))
                .lineLimit(1)

            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(verbatim: primaryValue)
                    .font(.system(size: 20, weight: .semibold))
                    .monospacedDigit()
                    .contentTransition(reduceMotion ? .identity : .numericText())
                    .foregroundStyle(primaryColor)
                    .lineLimit(1)
                    .minimumScaleFactor(0.82)

                if let primaryUnit {
                    Text(verbatim: primaryUnit)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(HimalayaColor.textTertiary(isDark))
                        .lineLimit(1)
                }
            }

            Text(verbatim: secondaryValue)
                .font(.system(size: 10.5, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(secondaryColor)
                .lineLimit(1)
                .minimumScaleFactor(0.84)
        }
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct UsageVerticalHairline: View {
    let isDark: Bool

    var body: some View {
        Rectangle()
            .fill(HimalayaColor.borderSubtle(isDark))
            .frame(width: 1, height: 42)
    }
}

// MARK: - Per-Model Telemetry Table (DisplayLink-Safe Pure Snapshot Rows)

private enum UsageTableColumns {
    static let compactThreshold: CGFloat = 480
    static let modelMinWidth: CGFloat = 140
    static let speedWidth: CGFloat = 86
    static let cacheWidth: CGFloat = 66
    static let tokensWidth: CGFloat = 100
    static let compactTokensWidth: CGFloat = 80
    static let costWidth: CGFloat = 72
    static let spacing: CGFloat = 6
}

/// Narrowly scoped `@Observable` container for the models & per-request tabs:
/// Tracks ONLY `activeTab`, shielding the `Models | Requests` segmented control from
/// 24H / 7D / 30D / All range switches, row updates, spinner, confirmation, and pricing updates.
private struct UsageModelsTableContainerView: View {
    @Bindable var viewModel: UsageViewModel
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.controlActiveState) private var controlActiveState

    var body: some View {
        let isDark = colorScheme == .dark
        let isRequestsTab = viewModel.activeTab == .requests
        let tabOptions: [HimalayaSegmentedOption<UsageViewTab>] = [
            HimalayaSegmentedOption(.models, title: l10n.usageTabModels),
            HimalayaSegmentedOption(.requests, title: l10n.usageTabRequests)
        ]

        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                HimalayaSegmentedControl(
                    options: tabOptions,
                    selection: $viewModel.activeTab
                )

                Spacer(minLength: 8)

                if isRequestsTab {
                    UsageRequestsFilterClusterView(viewModel: viewModel, l10n: l10n)
                }
            }

            if isRequestsTab {
                UsageRequestsCardContentView(
                    viewModel: viewModel,
                    l10n: l10n,
                    isDark: isDark,
                    theme: theme,
                    isWindowActive: controlActiveState != .inactive
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .transaction(value: viewModel.activeTab) { transaction in
                    transaction.animation = nil
                    transaction.disablesAnimations = true
                }
            } else {
                UsageModelsCardContentView(
                    viewModel: viewModel,
                    l10n: l10n,
                    isDark: isDark
                )
                .transaction(value: viewModel.activeTab) { transaction in
                    transaction.animation = nil
                    transaction.disablesAnimations = true
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: isRequestsTab ? .infinity : nil, alignment: .topLeading)
    }
}

private struct UsageModelsCardContentView: View {
    let viewModel: UsageViewModel
    let l10n: L10n
    let isDark: Bool

    var body: some View {
        let rows = viewModel.rowSnapshots(l10n: l10n)
        ConcentricCard {
            if rows.isEmpty {
                UsageModelsEmptyStateView(
                    viewModel: viewModel,
                    l10n: l10n,
                    isDark: isDark
                )
                .transition(.identity)
            } else {
                UsageModelsTableSectionView(
                    rows: rows,
                    activeSortKey: viewModel.sortKey,
                    l10n: l10n,
                    isDark: isDark,
                    onSelectSort: { key in
                        viewModel.selectSortKey(key)
                    },
                    onInspectModelRequests: { familyID in
                        viewModel.inspectRequests(forModelFamilyID: familyID)
                    }
                )
                .transition(.identity)
            }
        }
        .transaction(value: viewModel.rowDataRevision) { transaction in
            transaction.animation = nil
            transaction.disablesAnimations = true
        }
    }
}

// MARK: - Dynamic Model Filter & Timed-Only Controls (Zero Hardcoded Model List)

private struct UsageModelFilterMenuItem: View {
    let option: UsageRequestModelFilterOption
    let isSelected: Bool
    let onSelect: @MainActor @Sendable (String?) -> Void

    nonisolated init(
        option: UsageRequestModelFilterOption,
        isSelected: Bool,
        onSelect: @escaping @MainActor @Sendable (String?) -> Void
    ) {
        self.option = option
        self.isSelected = isSelected
        self.onSelect = onSelect
    }

    var body: some View {
        let label = "\(option.displayName) (\(option.requestCount))"
        Button {
            onSelect(option.canonicalFamilyID)
        } label: {
            if isSelected {
                Label(label, systemImage: "checkmark")
            } else {
                Text(verbatim: label)
            }
        }
    }
}

private struct UsageRequestsFilterClusterView: View {
    let viewModel: UsageViewModel
    let l10n: L10n

    var body: some View {
        let options = viewModel.availableRequestModels
        let activeFilterID = viewModel.selectedRequestModelFilter
        let selectedTitle: String = {
            guard let activeFilterID,
                  let matched = options.first(where: { $0.canonicalFamilyID == activeFilterID }) else {
                return l10n.usageFilterAllModels
            }
            return matched.displayName
        }()
        let onSelectModel: @MainActor @Sendable (String?) -> Void = { familyID in
            viewModel.selectRequestModelFilter(familyID)
        }

        HStack(spacing: 6) {
            UsageModelFilterMenuPill(
                title: selectedTitle,
                isActive: activeFilterID != nil,
                clearHelpText: l10n.usageFilterResetModelHelp,
                onClear: { viewModel.selectRequestModelFilter(nil) }
            ) {
                Button {
                    onSelectModel(nil)
                } label: {
                    if activeFilterID == nil {
                        Label(l10n.usageFilterAllModels, systemImage: "checkmark")
                    } else {
                        Text(l10n.usageFilterAllModels)
                    }
                }

                if !options.isEmpty {
                    Divider()
                }

                ForEach(options) { @Sendable option in
                    UsageModelFilterMenuItem(
                        option: option,
                        isSelected: option.canonicalFamilyID == activeFilterID,
                        onSelect: onSelectModel
                    )
                }
            }
            .frame(minWidth: 112, maxWidth: 196)

            UsageTimedOnlyToggleButton(
                title: l10n.usageFilterTimedOnly,
                helpText: l10n.usageFilterTimedOnlyHelp,
                isActive: viewModel.requestTimingFilter == .timedOnly
            ) {
                viewModel.toggleTimedOnlyFilter()
            }
        }
    }
}

private struct UsageModelFilterMenuPill<MenuContent: View>: View {
    let title: String
    let isActive: Bool
    let clearHelpText: String
    let onClear: @MainActor () -> Void
    private let menuContent: MenuContent

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    init(
        title: String,
        isActive: Bool,
        clearHelpText: String,
        onClear: @escaping @MainActor () -> Void,
        @ViewBuilder content: () -> MenuContent
    ) {
        self.title = title
        self.isActive = isActive
        self.clearHelpText = clearHelpText
        self.onClear = onClear
        self.menuContent = content()
    }

    var body: some View {
        let isDark = colorScheme == .dark
        let increasedContrast = colorSchemeContrast == .increased
        let shape = RoundedRectangle(cornerRadius: HimalayaRadius.control, style: .continuous)
        let bgColor: Color = if isActive {
            theme.accent.opacity(isHovered ? (isDark ? 0.24 : 0.16) : (isDark ? 0.18 : 0.12))
        } else {
            isHovered ? HimalayaColor.controlSurfaceHover(isDark) : HimalayaColor.controlSurface(isDark)
        }
        let borderColor: Color = if isActive {
            theme.accent.opacity(increasedContrast ? 0.65 : (isDark ? 0.45 : 0.38))
        } else {
            HimalayaColor.borderControl(isDark, increasedContrast: increasedContrast)
        }
        let textColor: Color = isActive ? theme.accent : HimalayaColor.textPrimary(isDark)

        Menu {
            menuContent
        } label: {
            HStack(spacing: 6) {
                Text(title)
                    .font(.system(size: 12.5, weight: isActive ? .semibold : .medium))
                    .foregroundStyle(textColor)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 4)

                if isActive {
                    Color.clear
                        .frame(width: 16, height: 16)
                } else {
                    HimalayaIcon("chevron.up.chevron.down", size: 10)
                        .foregroundStyle(HimalayaColor.textTertiary(isDark))
                        .accessibilityHidden(true)
                }
            }
            .padding(.leading, 11)
            .padding(.trailing, isActive ? 8 : 10)
            .frame(height: HimalayaControlHeight.standard)
            .background(bgColor, in: shape)
            .overlay(
                ZStack {
                    shape.strokeBorder(borderColor, lineWidth: 1)
                    HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused)
                }
            )
            .frame(minHeight: HimalayaHitTarget.minimum)
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(HimalayaPressButtonStyle())
        .focusEffectDisabled()
        .focused($isFocused)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isHovered)
        .accessibilityLabel(title)
        .onHover { isHovered = $0 }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
        .overlay(alignment: .trailing) {
            if isActive {
                UsageFilterInlineClearButton(
                    iconColor: theme.accent,
                    helpText: clearHelpText,
                    action: onClear
                )
                .padding(.trailing, 4)
            }
        }
    }
}

private struct UsageFilterInlineClearButton: View {
    let iconColor: Color
    let helpText: String
    let action: @MainActor () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    var body: some View {
        let isDark = colorScheme == .dark
        let shape = Circle()

        Button {
            HimalayaHaptics.tap()
            action()
        } label: {
            HimalayaIcon("xmark.circle.fill", size: 12)
                .foregroundStyle(iconColor.opacity(isHovered ? 1.0 : 0.82))
                .frame(width: 22, height: 22)
                .background(isHovered ? HimalayaColor.hoverNeutral(isDark) : Color.clear, in: shape)
                .overlay(HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused))
                .frame(minWidth: 26, minHeight: HimalayaHitTarget.minimum)
                .contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .focusEffectDisabled()
        .focused($isFocused)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isHovered)
        .accessibilityLabel(helpText)
        .help(helpText)
        .onHover { isHovered = $0 }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }
}

private struct UsageTimedOnlyToggleButton: View {
    let title: String
    let helpText: String
    let isActive: Bool
    let action: @MainActor () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    var body: some View {
        let isDark = colorScheme == .dark
        let increasedContrast = colorSchemeContrast == .increased
        let shape = RoundedRectangle(cornerRadius: HimalayaRadius.control, style: .continuous)
        let bgColor: Color = if isActive {
            theme.accent.opacity(isHovered ? (isDark ? 0.24 : 0.16) : (isDark ? 0.18 : 0.12))
        } else {
            isHovered ? HimalayaColor.controlSurfaceHover(isDark) : HimalayaColor.controlSurface(isDark)
        }
        let borderColor: Color = if isActive {
            theme.accent.opacity(increasedContrast ? 0.65 : (isDark ? 0.45 : 0.38))
        } else {
            HimalayaColor.borderControl(isDark, increasedContrast: increasedContrast)
        }
        let fgColor: Color = isActive ? theme.accent : HimalayaColor.textPrimary(isDark)

        Button {
            HimalayaHaptics.snap()
            action()
        } label: {
            HStack(spacing: 6) {
                Circle()
                    .fill(isActive ? theme.accent : HimalayaColor.textTertiary(isDark))
                    .frame(width: 6, height: 6)
                Text(title)
                    .font(.system(size: 12.5, weight: isActive ? .semibold : .medium))
                    .foregroundStyle(fgColor)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, 10)
            .frame(height: HimalayaControlHeight.standard)
            .background(bgColor, in: shape)
            .overlay(
                ZStack {
                    shape.strokeBorder(borderColor, lineWidth: 1)
                    HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused)
                }
            )
            .frame(minHeight: HimalayaHitTarget.minimum)
            .contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .focusEffectDisabled()
        .focused($isFocused)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isHovered)
        .accessibilityLabel(title)
        .accessibilityAddTraits(isActive ? .isSelected : [])
        .help(helpText)
        .onHover { isHovered = $0 }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }
}

// MARK: - Per-Request Virtualized Card & Sortable Header

private struct UsageRequestsCardContentView: View {
    let viewModel: UsageViewModel
    let l10n: L10n
    let isDark: Bool
    let theme: HimalayaTheme
    let isWindowActive: Bool

    @State private var isCompactWidth = false

    var body: some View {
        let requests = viewModel.filteredRequests
        let hasAnyInWindow = viewModel.hasRequestsInWindow
        let isFiltering = viewModel.requestQueryState.isFiltering

        ConcentricCard {
            if !hasAnyInWindow {
                UsageModelsEmptyStateView(
                    viewModel: viewModel,
                    l10n: l10n,
                    isDark: isDark
                )
                .transition(.identity)
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    UsageRequestsTableHeaderRowView(
                        activeSortKey: viewModel.requestSortKey,
                        isCompactWidth: isCompactWidth,
                        l10n: l10n,
                        isDark: isDark
                    ) { key in
                        viewModel.selectRequestSortKey(key)
                    }

                    HimalayaRowDivider()

                    if requests.isEmpty && !isFiltering {
                        HimalayaEmptyStateView(
                            kind: .filtered,
                            title: l10n.usageEmptyRequestsFiltered,
                            actionTitle: l10n.usageResetFilter,
                            actionSystemImage: "line.3.horizontal.decrease.circle"
                        ) {
                            viewModel.resetRequestFilters()
                        } icon: {
                            UsageModuleMark(size: 20, isSelected: false)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .transition(.identity)
                    } else if requests.isEmpty {
                        Color.clear
                            .frame(maxWidth: .infinity, minHeight: 160, maxHeight: .infinity)
                            .transition(.identity)
                    } else {
                        UsageRequestTableView(
                            requests: requests,
                            dataRevision: viewModel.requestDataRevision,
                            scrollToTopToken: viewModel.requestScrollToTopToken,
                            selectedKey: viewModel.selectedRequestKey,
                            referenceDate: viewModel.effectiveReferenceDate,
                            theme: theme,
                            isWindowActive: isWindowActive,
                            l10n: l10n,
                            onSelectRequest: { key in
                                viewModel.selectRequestRow(key)
                            },
                            onInspectRequest: { key in
                                viewModel.inspectRequest(key)
                            },
                            onCopySummary: { record in
                                viewModel.copyRequestSummary(record, l10n: l10n)
                            },
                            onFilterModel: { familyID in
                                viewModel.selectRequestModelFilter(familyID)
                            },
                            fastRowIndexLookup: { key in
                                viewModel.fastRowIndexInFilteredRequests(for: key)
                            }
                        )
                        .frame(maxWidth: .infinity, minHeight: 160, maxHeight: .infinity)
                        .transition(.identity)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .onGeometryChange(for: Bool.self) { proxy in
                    proxy.size.width > 0 && proxy.size.width < UsageRequestTableColumns.compactThreshold
                } action: { nextCompact in
                    if isCompactWidth != nextCompact {
                        isCompactWidth = nextCompact
                    }
                }
            }
        }
        .transaction(value: viewModel.requestDataRevision) { transaction in
            transaction.animation = nil
            transaction.disablesAnimations = true
        }
        .transaction(value: hasAnyInWindow) { transaction in
            transaction.animation = nil
            transaction.disablesAnimations = true
        }
    }
}

private struct UsageRequestsTableHeaderRowView: View {
    let activeSortKey: UsageRequestSortKey
    let isCompactWidth: Bool
    let l10n: L10n
    let isDark: Bool
    let onSelectSort: @MainActor (UsageRequestSortKey) -> Void

    var body: some View {
        let compact = isCompactWidth

        HStack(spacing: UsageRequestTableColumns.spacing) {
            UsageSortHeaderButton(
                title: l10n.usageColTimeModel,
                isActive: activeSortKey == .timeDescending,
                alignment: .leading
            ) {
                onSelectSort(.timeDescending)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            UsageSortHeaderButton(
                title: l10n.usageColSpeedTPS,
                isActive: activeSortKey == .decodeSpeedDescending,
                alignment: .trailing
            ) {
                onSelectSort(.decodeSpeedDescending)
            }
            .frame(
                width: compact ? UsageRequestTableColumns.compactSpeedWidth : UsageRequestTableColumns.speedWidth,
                alignment: .trailing
            )

            if !compact {
                UsageSortHeaderButton(
                    title: l10n.usageColCache,
                    isActive: activeSortKey == .cacheHitRateDescending,
                    alignment: .trailing
                ) {
                    onSelectSort(.cacheHitRateDescending)
                }
                .frame(width: UsageRequestTableColumns.cacheWidth, alignment: .trailing)
            }

            UsageSortHeaderButton(
                title: l10n.usageColTokens,
                isActive: activeSortKey == .tokensDescending,
                alignment: .trailing
            ) {
                onSelectSort(.tokensDescending)
            }
            .frame(
                width: compact ? UsageRequestTableColumns.compactTokensWidth : UsageRequestTableColumns.tokensWidth,
                alignment: .trailing
            )

            UsageSortHeaderButton(
                title: l10n.usageColCost,
                isActive: activeSortKey == .costDescending,
                alignment: .trailing
            ) {
                onSelectSort(.costDescending)
            }
            .frame(
                width: compact ? UsageRequestTableColumns.compactCostWidth : UsageRequestTableColumns.costWidth,
                alignment: .trailing
            )
        }
        .padding(.horizontal, UsageRequestTableColumns.rowHorizontalPadding)
    }
}

private struct UsageModelsEmptyStateView: View {
    let viewModel: UsageViewModel
    let l10n: L10n
    let isDark: Bool

    @State private var scanRevealPhase: ProbingRevealPhase = .hidden

    var body: some View {
        let activeScanTaskID = viewModel.activeScanTaskID
        let isInitialScanning = viewModel.telemetryMachine.snapshotPresence == .none
            && scanRevealPhase.isRevealed(for: activeScanTaskID)
        let isFilteredEmpty = viewModel.selectedTimeRange != .all && viewModel.hasRawRecordsAcrossAllRanges

        VStack(spacing: 0) {
            if isInitialScanning {
                VStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                    Text(l10n.usageScanning)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                }
                .frame(maxWidth: .infinity, minHeight: 148)
            } else if isFilteredEmpty {
                HimalayaEmptyStateView(
                    kind: .filtered,
                    title: l10n.usageEmptyWindow,
                    actionTitle: l10n.usageResetFilter,
                    actionSystemImage: "calendar"
                ) {
                    viewModel.resetTimeRangeFilter()
                } icon: {
                    UsageModuleMark(size: 20, isSelected: false)
                }
            } else {
                HimalayaEmptyStateView(
                    kind: .initial,
                    title: viewModel.selectedTimeRange == .all ? l10n.usageEmptyInitialTitle : l10n.usageEmptyWindow,
                    message: l10n.usageEmptyInitialMessage,
                    actionTitle: viewModel.selectedTimeRange != .all ? l10n.usageShowAllRange : l10n.rescan,
                    actionSystemImage: viewModel.selectedTimeRange != .all ? "calendar" : "arrow.clockwise"
                ) {
                    if viewModel.selectedTimeRange != .all {
                        viewModel.resetTimeRangeFilter()
                    } else {
                        viewModel.manualRescan()
                    }
                } icon: {
                    UsageModuleMark(size: 20, isSelected: false)
                }
            }
        }
        .task(id: activeScanTaskID) {
            await updateScanRevealPhase(for: activeScanTaskID)
        }
    }

    private func updateScanRevealPhase(for taskID: UInt64) async {
        guard taskID != 0 else {
            scanRevealPhase = .hidden
            return
        }
        scanRevealPhase = .waiting(taskID: taskID)
        do {
            try await Task.sleep(for: .milliseconds(150))
        } catch {
            return
        }
        if !Task.isCancelled && viewModel.activeScanTaskID == taskID {
            scanRevealPhase = .revealed(taskID: taskID)
        }
    }
}

private struct UsageModelsTableSectionView: View {
    let rows: [UsageModelRowSnapshot]
    let activeSortKey: UsageModelSortKey
    let l10n: L10n
    let isDark: Bool
    let onSelectSort: @MainActor (UsageModelSortKey) -> Void
    let onInspectModelRequests: @MainActor @Sendable (String) -> Void

    @State private var isCompactWidth = false

    var body: some View {
        let compact = isCompactWidth
        let drillDown = onInspectModelRequests
        let drillHelp = l10n.usageDrillDownRequestsHelp

        VStack(alignment: .leading, spacing: 0) {
            UsageTableHeaderRowView(
                activeSortKey: activeSortKey,
                isCompactWidth: compact,
                l10n: l10n,
                isDark: isDark,
                onSelectSort: onSelectSort
            )

            HimalayaRowDivider()

            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(rows) { @Sendable row in
                    UsageModelRowView(
                        row: row,
                        isDark: isDark,
                        isCompactWidth: compact,
                        drillDownHelp: drillHelp,
                        onInspectRequests: drillDown
                    )
                    .equatable()
                }
            }
        }
        .onGeometryChange(for: Bool.self) { proxy in
            proxy.size.width > 0 && proxy.size.width < UsageTableColumns.compactThreshold
        } action: { nextCompact in
            if isCompactWidth != nextCompact {
                isCompactWidth = nextCompact
            }
        }
    }
}

private struct UsageTableHeaderRowView: View {
    let activeSortKey: UsageModelSortKey
    let isCompactWidth: Bool
    let l10n: L10n
    let isDark: Bool
    let onSelectSort: @MainActor (UsageModelSortKey) -> Void

    var body: some View {
        HStack(spacing: UsageTableColumns.spacing) {
            HStack(spacing: 4) {
                Text(l10n.usageColModel)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    .lineLimit(1)

                Text(verbatim: "·")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(HimalayaColor.textTertiary(isDark).opacity(0.65))

                UsageSortHeaderButton(
                    title: l10n.usageColRequests,
                    isActive: activeSortKey == .requestsDescending,
                    alignment: .leading
                ) {
                    onSelectSort(.requestsDescending)
                }
            }
            .frame(minWidth: UsageTableColumns.modelMinWidth, maxWidth: .infinity, alignment: .leading)

            if !isCompactWidth {
                UsageSortHeaderButton(
                    title: l10n.usageColSpeed,
                    isActive: activeSortKey == .decodeSpeedDescending,
                    alignment: .trailing
                ) {
                    onSelectSort(.decodeSpeedDescending)
                }
                .frame(width: UsageTableColumns.speedWidth, alignment: .trailing)

                UsageSortHeaderButton(
                    title: l10n.usageColCache,
                    isActive: activeSortKey == .cacheHitRateDescending,
                    alignment: .trailing
                ) {
                    onSelectSort(.cacheHitRateDescending)
                }
                .frame(width: UsageTableColumns.cacheWidth, alignment: .trailing)
            }

            UsageSortHeaderButton(
                title: l10n.usageColTokens,
                isActive: activeSortKey == .tokensDescending,
                alignment: .trailing
            ) {
                onSelectSort(.tokensDescending)
            }
            .frame(
                width: isCompactWidth ? UsageTableColumns.compactTokensWidth : UsageTableColumns.tokensWidth,
                alignment: .trailing
            )

            UsageSortHeaderButton(
                title: l10n.usageColCost,
                isActive: activeSortKey == .costDescending,
                alignment: .trailing
            ) {
                onSelectSort(.costDescending)
            }
            .frame(width: UsageTableColumns.costWidth, alignment: .trailing)
        }
        .padding(.horizontal, 4)
    }
}

private struct UsageSortHeaderButton: View {
    let title: String
    let isActive: Bool
    let alignment: Alignment
    let action: @MainActor () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    var body: some View {
        let isDark = colorScheme == .dark
        let increasedContrast = colorSchemeContrast == .increased
        let shape = RoundedRectangle(cornerRadius: HimalayaRadius.control, style: .continuous)

        Button(action: triggerSort) {
            HStack(spacing: 3) {
                Text(title)
                    .font(.system(size: 11, weight: isActive ? .semibold : .medium))
                    .foregroundStyle(
                        isActive
                            ? HimalayaColor.textPrimary(isDark)
                            : (isHovered ? HimalayaColor.textSecondary(isDark) : HimalayaColor.textTertiary(isDark))
                    )
                    .lineLimit(1)

                // Fixed-width sort arrow slot guarantees 0pt horizontal shift when toggling sort column (P2-5).
                HimalayaIcon("chevron.down", size: 8.5)
                    .foregroundStyle(theme.accent)
                    .frame(width: 10, height: 10)
                    .opacity(isActive ? 1.0 : 0.0)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 6)
            .frame(height: HimalayaControlHeight.standard, alignment: alignment)
            .background(
                isHovered ? HimalayaColor.hoverNeutral(isDark) : Color.clear,
                in: shape
            )
            .overlay(
                ZStack {
                    shape.strokeBorder(
                        isHovered ? HimalayaColor.borderSubtle(isDark, increasedContrast: increasedContrast) : Color.clear,
                        lineWidth: 1
                    )
                    HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused)
                }
            )
            .frame(minHeight: HimalayaHitTarget.minimum)
            .contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .focusEffectDisabled()
        .focused($isFocused)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isHovered)
        .accessibilityAddTraits(isActive ? .isSelected : [])
        .onHover { isHovered = $0 }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }

    private func triggerSort() {
        HimalayaHaptics.snap()
        action()
    }
}

/// Pure-value model telemetry row with `nonisolated init` for Swift 6 DisplayLink safety inside `ForEach`.
private struct UsageModelRowView: View, Equatable {
    let row: UsageModelRowSnapshot
    let isDark: Bool
    let isCompactWidth: Bool
    let drillDownHelp: String
    let onInspectRequests: (@MainActor @Sendable (String) -> Void)?

    nonisolated init(
        row: UsageModelRowSnapshot,
        isDark: Bool,
        isCompactWidth: Bool = false,
        drillDownHelp: String = "",
        onInspectRequests: (@MainActor @Sendable (String) -> Void)? = nil
    ) {
        self.row = row
        self.isDark = isDark
        self.isCompactWidth = isCompactWidth
        self.drillDownHelp = drillDownHelp
        self.onInspectRequests = onInspectRequests
    }

    nonisolated static func == (lhs: UsageModelRowView, rhs: UsageModelRowView) -> Bool {
        lhs.row == rhs.row
            && lhs.isDark == rhs.isDark
            && lhs.isCompactWidth == rhs.isCompactWidth
            && lhs.drillDownHelp == rhs.drillDownHelp
    }

    var body: some View {
        let cacheColor = UsageColorStyle.cacheColor(for: row.cacheTone, isDark: isDark)

        VStack(alignment: .leading, spacing: 0) {
            if row.showTopDivider {
                HimalayaRowDivider()
            }

            HStack(spacing: UsageTableColumns.spacing) {
                // Column 1: Model display name & provenance/requests subtitle (minWidth >= 140pt)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: row.displayName)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(HimalayaColor.textPrimary(isDark))
                        .lineLimit(1)
                        .truncationMode(.tail)

                    HStack(spacing: 5) {
                        Text(verbatim: row.requestsSubtitle)
                            .font(.system(size: 10.5, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(HimalayaColor.textTertiary(isDark))
                            .lineLimit(1)

                        if row.isUnpriced {
                            HStack(spacing: 3) {
                                Circle()
                                    .fill(HimalayaColor.statusAmber(isDark))
                                    .frame(width: 5, height: 5)
                                Text(verbatim: row.unpricedShortLabel)
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(HimalayaColor.statusAmber(isDark))
                                    .lineLimit(1)
                            }
                        } else if row.hasHistoricalRateBadge {
                            Text(verbatim: "· \(row.provenanceShortText)")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                                .lineLimit(1)
                        }
                    }
                }
                .frame(minWidth: UsageTableColumns.modelMinWidth, maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .help(drillDownHelp)
                .onTapGesture {
                    guard let onInspectRequests else { return }
                    HimalayaHaptics.snap()
                    onInspectRequests(row.id)
                }

                if !isCompactWidth {
                    // Column 2: Decode Speed + Median TTFT
                    VStack(alignment: .trailing, spacing: 3) {
                        Text(verbatim: row.decodeSpeedText)
                            .font(.system(size: 11.5, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(HimalayaColor.textPrimary(isDark))
                            .lineLimit(1)

                        Text(verbatim: row.ttftText)
                            .font(.system(size: 10, weight: .regular))
                            .monospacedDigit()
                            .foregroundStyle(HimalayaColor.textTertiary(isDark))
                            .lineLimit(1)
                    }
                    .frame(width: UsageTableColumns.speedWidth, alignment: .trailing)

                    // Column 3: Cache Hit Rate + Pure SwiftUI Proportional Micro-Bar
                    VStack(alignment: .trailing, spacing: 5) {
                        Text(verbatim: row.cacheHitText)
                            .font(.system(size: 11.5, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(cacheColor)
                            .lineLimit(1)

                        ZStack(alignment: .leading) {
                            Capsule(style: .circular)
                                .fill(HimalayaColor.segmentedTrack(isDark))
                                .frame(width: 48, height: 3)
                                .opacity(row.cacheFillFraction == nil ? 0.45 : 1.0)

                            if let fraction = row.cacheFillFraction {
                                Capsule(style: .circular)
                                    .fill(cacheColor)
                                    .frame(width: max(2, 48 * fraction), height: 3)
                            }
                        }
                    }
                    .frame(width: UsageTableColumns.cacheWidth, alignment: .trailing)
                }

                // Column 4: Total Tokens (+ In / Out / Cache R Breakdown when inner width >= 480pt)
                VStack(alignment: .trailing, spacing: 3) {
                    Text(verbatim: row.totalTokensText)
                        .font(.system(size: 11.5, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(HimalayaColor.textPrimary(isDark))
                        .lineLimit(1)

                    if !isCompactWidth {
                        Text(verbatim: row.tokenBreakdownText)
                            .font(.system(size: 10, weight: .regular))
                            .monospacedDigit()
                            .foregroundStyle(HimalayaColor.textTertiary(isDark))
                            .lineLimit(1)
                            .minimumScaleFactor(0.84)
                    }
                }
                .frame(
                    width: isCompactWidth ? UsageTableColumns.compactTokensWidth : UsageTableColumns.tokensWidth,
                    alignment: .trailing
                )

                // Column 5: Est. Cost + Progressive Disclosure Popover (Unit Rates, Thinking, E2E)
                UsageModelCostDisclosureTrigger(
                    costText: row.costText,
                    isUnpriced: row.isUnpriced,
                    detail: row.detail,
                    isDark: isDark
                )
                .frame(width: UsageTableColumns.costWidth, alignment: .trailing)
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 4)
            .frame(minHeight: HimalayaControlHeight.rowMin)
        }
        .transition(.identity)
    }
}

private struct UsageModelCostDisclosureTrigger: View {
    let costText: String
    let isUnpriced: Bool
    let detail: UsageModelDetailSnapshot
    let isDark: Bool

    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var triggerState: PopoverTriggerState = .idle
    @State private var hoverPhase: PopoverHoverPhase = .idle
    @State private var hoverTimerTask: Task<Void, Never>?
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    var body: some View {
        let increasedContrast = colorSchemeContrast == .increased
        let shape = RoundedRectangle(cornerRadius: HimalayaRadius.control, style: .continuous)
        let activeHighlight = hoverPhase.isHoveringTrigger || triggerState.isPresented

        Button(action: handleClick) {
            Text(verbatim: costText)
                .font(.system(size: 12.5, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(
                    isUnpriced
                        ? HimalayaColor.statusAmber(isDark)
                        : HimalayaColor.textPrimary(isDark)
                )
                .lineLimit(1)
                .padding(.horizontal, 6)
                .frame(height: HimalayaControlHeight.standard, alignment: .trailing)
                .background(
                    activeHighlight ? HimalayaColor.hoverNeutral(isDark) : Color.clear,
                    in: shape
                )
                .overlay(
                    ZStack {
                        shape.strokeBorder(
                            activeHighlight ? HimalayaColor.borderSubtle(isDark, increasedContrast: increasedContrast) : Color.clear,
                            lineWidth: 1
                        )
                        HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused)
                    }
                )
                .frame(minHeight: HimalayaHitTarget.minimum)
                .contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .focusEffectDisabled()
        .focused($isFocused)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: activeHighlight)
        .accessibilityLabel("\(detail.displayName) \(costText)")
        .onHover { hovering in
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
        .popover(isPresented: $triggerState.isPresented, arrowEdge: .trailing) {
            UsageModelDetailPopoverCard(detail: detail, accent: theme.accent)
                .onHover { hovering in
                    guard triggerState != .pinnedByClick else { return }
                    applyHoverEvent(.popoverHoverChanged(hovering))
                }
        }
    }

    private func handleClick() {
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
                    guard !Task.isCancelled else { return }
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
                    guard !Task.isCancelled else { return }
                    applyHoverEvent(.closeTimerFired)
                }
            case .emitTrigger(let triggerEvent):
                triggerState.handle(triggerEvent)
            }
        }
    }
}

private struct UsageModelDetailPopoverCard: View {
    let detail: UsageModelDetailSnapshot
    let accent: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 7) {
                    Circle()
                        .fill(accent)
                        .frame(width: 7, height: 7)
                    Text(verbatim: detail.displayName)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(Color.white)
                        .lineLimit(1)
                }

                Text(verbatim: detail.canonicalFamilyID)
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(0.55))
                    .lineLimit(1)
            }

            UsagePopoverKeyValueRow(label: detail.sourceLabel, value: detail.sourceValue)

            Rectangle()
                .fill(Color.white.opacity(0.10))
                .frame(height: 1)

            // Unit rates ($/1M) rendered dynamically via ForEach (P2-3)
            VStack(alignment: .leading, spacing: 4) {
                Text(detail.unitRatesHeader)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.58))

                if let hint = detail.unpricedHint {
                    Text(hint)
                        .font(.system(size: 11))
                        .foregroundStyle(Color(red: 0.969, green: 0.714, blue: 0.235))
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    ForEach(detail.rateLines) { @Sendable line in
                        UsagePopoverKeyValueRow(label: line.label, value: line.value)
                    }
                    if let tierLabel = detail.aboveTierLabel, let tierValue = detail.aboveTierValue {
                        UsagePopoverKeyValueRow(label: tierLabel, value: tierValue)
                    }
                }
            }

            Rectangle()
                .fill(Color.white.opacity(0.10))
                .frame(height: 1)

            // Telemetry breakdown (exact tokens, thinking, decode & E2E speed, median TTFT)
            VStack(alignment: .leading, spacing: 4) {
                Text(detail.telemetryHeader)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.58))

                UsagePopoverKeyValueRow(label: detail.requestsLabel, value: detail.requestsValue)
                UsagePopoverKeyValueRow(label: detail.inputLabel, value: detail.inputValue)
                UsagePopoverKeyValueRow(label: detail.outputLabel, value: detail.outputValue)
                if let thinkingLabel = detail.thinkingLabel, let thinkingValue = detail.thinkingValue {
                    UsagePopoverKeyValueRow(label: thinkingLabel, value: thinkingValue)
                }
                UsagePopoverKeyValueRow(label: detail.cacheReadLabel, value: detail.cacheReadValue)
                if let cwLabel = detail.cacheWriteLabel, let cwValue = detail.cacheWriteValue {
                    UsagePopoverKeyValueRow(label: cwLabel, value: cwValue)
                }
                UsagePopoverKeyValueRow(label: detail.decodeSpeedLabel, value: detail.decodeSpeedValue)
                UsagePopoverKeyValueRow(label: detail.e2eSpeedLabel, value: detail.e2eSpeedValue)
                UsagePopoverKeyValueRow(label: detail.ttftLabel, value: detail.ttftValue)
            }
        }
        .padding(14)
        .frame(width: 264)
        .background(Color(red: 0.085, green: 0.095, blue: 0.120))
        .preferredColorScheme(.dark)
    }
}

private struct UsagePopoverKeyValueRow: View {
    let label: String
    let value: String

    nonisolated init(label: String, value: String) {
        self.label = label
        self.value = value
    }

    var body: some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.system(size: 11, weight: .regular))
                .foregroundStyle(Color.white.opacity(0.72))
                .lineLimit(1)
            Spacer(minLength: 6)
            Text(verbatim: value)
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(Color.white.opacity(0.95))
                .lineLimit(1)
        }
    }
}

// MARK: - Semantic Color Mapping

private enum UsageColorStyle {
    static func cacheColor(for tone: UsageCacheTone, isDark: Bool) -> Color {
        switch tone {
        case .warm:
            return HimalayaColor.statusGreen(isDark)
        case .partial:
            return HimalayaColor.statusAmber(isDark)
        case .cold:
            return HimalayaColor.statusRed(isDark)
        case .unavailable:
            return HimalayaColor.textTertiary(isDark)
        }
    }
}

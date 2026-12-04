import Foundation
import HimalayaCore
import HimalayaDesign
import SwiftUI

// MARK: - Main Usage Workspace Module View

public struct UsageModuleView: View {
    @Bindable public var viewModel: UsageViewModel
    public let l10n: L10n
    public let onOpenSettings: (() -> Void)?

    @Environment(\.controlActiveState) private var controlActiveState

    public init(
        viewModel: UsageViewModel,
        l10n: L10n,
        onOpenSettings: (() -> Void)? = nil
    ) {
        self.viewModel = viewModel
        self.l10n = l10n
        self.onOpenSettings = onOpenSettings
    }

    public var body: some View {
        HimalayaPageScaffold(
            moduleKey: WorkspaceModuleID.usage.rawValue,
            title: l10n.moduleUsage,
            layoutMode: .scrolling,
            widthPolicy: .workbench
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
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .headerBadge {
            UsageOfflineSnapshotBadgeContainer(viewModel: viewModel, l10n: l10n)
        }
        .headerStatus {
            UsageMethodologyHelpTrigger(l10n: l10n)
        }
        .headerUtilities {
            if let onOpenSettings {
                HimalayaIconButton(
                    systemImage: "gearshape",
                    helpText: l10n.openSettings,
                    action: onOpenSettings
                )
            }
        }
        .headerSecondary {
            UsageHeaderRescanButtonView(viewModel: viewModel, l10n: l10n)
        }
        .headerOverflowMenu(helpText: l10n.moreActions) {
            UsageHeaderOverflowMenuContent(
                viewModel: viewModel,
                l10n: l10n,
                onOpenSettings: onOpenSettings
            )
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

private struct UsageHeaderOverflowMenuContent: View {
    let viewModel: UsageViewModel
    let l10n: L10n
    let onOpenSettings: (() -> Void)?

    var body: some View {
        Button(l10n.rescan) {
            viewModel.manualRescan()
        }
        .disabled(viewModel.isScanning)

        if let onOpenSettings {
            Divider()
            Button(l10n.openSettings, action: onOpenSettings)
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
            viewModel.syncStatusText(l10n: l10n),
            systemImage: "arrow.clockwise",
            isLoading: viewModel.isScanning,
            isConfirmed: viewModel.isScanConfirmed
        ) {
            viewModel.manualRescan()
        }
        .help(l10n.rescan)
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
    let viewModel: UsageViewModel
    let l10n: L10n

    var body: some View {
        HStack(spacing: 8) {
            UsageRangePresetStripView(
                selectedPreset: viewModel.selectedRangePreset,
                l10n: l10n,
                onSelect: { preset in
                    viewModel.selectRangePreset(preset)
                }
            )

            Spacer(minLength: 8)

            UsagePricingControlsClusterView(viewModel: viewModel, l10n: l10n)
        }
    }
}

private struct UsageRangePresetStripView: View {
    let selectedPreset: UsageRangePreset
    let l10n: L10n
    let onSelect: @MainActor (UsageRangePreset) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    var body: some View {
        let isDark = colorScheme == .dark
        let increasedContrast = colorSchemeContrast == .increased
        let trackShape = RoundedRectangle(cornerRadius: HimalayaRadius.control, style: .continuous)

        HStack(spacing: 2) {
            UsageRangePresetOptionButton(
                title: l10n.usageRangePresetLabel(.today),
                isSelected: selectedPreset == .today,
                action: { onSelect(.today) }
            )
            UsageRangePresetOptionButton(
                title: l10n.usageRangePresetLabel(.last24h),
                isSelected: selectedPreset == .last24h,
                action: { onSelect(.last24h) }
            )
            UsageRangePresetOptionButton(
                title: l10n.usageRangePresetLabel(.days7),
                isSelected: selectedPreset == .days7,
                action: { onSelect(.days7) }
            )
            UsageRangePresetOptionButton(
                title: l10n.usageRangePresetLabel(.days14),
                isSelected: selectedPreset == .days14,
                action: { onSelect(.days14) }
            )
            UsageRangePresetOptionButton(
                title: l10n.usageRangePresetLabel(.days30),
                isSelected: selectedPreset == .days30,
                action: { onSelect(.days30) }
            )
            UsageRangePresetOptionButton(
                title: l10n.usageRangePresetLabel(.all),
                isSelected: selectedPreset == .all,
                action: { onSelect(.all) }
            )
        }
        .padding(2)
        .frame(height: HimalayaControlHeight.standard)
        .background(HimalayaColor.segmentedTrack(isDark), in: trackShape)
        .overlay(
            trackShape.strokeBorder(
                HimalayaColor.borderSubtle(isDark, increasedContrast: increasedContrast),
                lineWidth: 1
            )
        )
    }
}

private struct UsageRangePresetOptionButton: View {
    let title: String
    let isSelected: Bool
    let action: @MainActor () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    var body: some View {
        let isDark = colorScheme == .dark
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        let bgColor: Color = if isSelected {
            HimalayaColor.cardSurface(isDark)
        } else if isHovered {
            HimalayaColor.hoverNeutral(isDark)
        } else {
            Color.clear
        }

        Button {
            HimalayaHaptics.snap()
            action()
        } label: {
            Text(verbatim: title)
                .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                .foregroundStyle(
                    isSelected
                        ? HimalayaColor.textPrimary(isDark)
                        : HimalayaColor.textSecondary(isDark)
                )
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 8)
                .frame(height: 28)
                .background(bgColor, in: shape)
                .overlay(HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused))
                .frame(minHeight: HimalayaHitTarget.minimum)
                .contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .focusEffectDisabled()
        .focused($isFocused)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isSelected)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .onHover { isHovered = $0 }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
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

// MARK: - Unified CC Switch Overview Card (Clickable Hero KPIs + Expandable Breakdown + Trend Chart)

private struct UsageHeroMetricStripSection: View {
    let viewModel: UsageViewModel
    let l10n: L10n

    var body: some View {
        UsageHeroMetricStripView(
            metrics: viewModel.heroMetrics,
            activeMetric: viewModel.activeOverviewMetric,
            breakdownState: viewModel.tokenBreakdownState,
            trendSeries: viewModel.trendChartSeries(l10n: l10n),
            chartStyle: viewModel.trendChartStyle,
            l10n: l10n,
            onSelectMetric: { metric in
                viewModel.selectOverviewMetric(metric)
            },
            onToggleBreakdown: {
                viewModel.toggleTokenBreakdown()
            },
            onSelectChartStyle: { style in
                viewModel.selectTrendChartStyle(style)
            }
        )
    }
}

private struct UsageHeroMetricStripView: View {
    let metrics: UsageHeroMetricSnapshot
    let activeMetric: UsageOverviewMetric
    let breakdownState: UsageTokenBreakdownState
    let trendSeries: UsageTrendSeriesSnapshot
    let chartStyle: UsageTrendChartStyle
    let l10n: L10n
    let onSelectMetric: @MainActor (UsageOverviewMetric) -> Void
    let onToggleBreakdown: @MainActor () -> Void
    let onSelectChartStyle: @MainActor (UsageTrendChartStyle) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let isDark = colorScheme == .dark
        let cacheTone = UsageCacheTone.classify(metrics.overallCacheHitRate)
        let cacheValueColor = UsageColorStyle.cacheColor(for: cacheTone, isDark: isDark)

        ConcentricCard {
            VStack(alignment: .leading, spacing: 10) {
                // 4 Clickable Hero Metric Tiles (switching the active trend chart metric)
                HStack(spacing: 0) {
                    UsageHeroMetricTileButton(
                        label: l10n.usageHeroTotalCostTitle,
                        tooltip: nil,
                        primaryValue: UsageViewModel.formatCostUSD(metrics.totalCostUSD),
                        primaryColor: HimalayaColor.textPrimary(isDark),
                        accentBarColor: theme.accent,
                        isSelected: activeMetric == .cost,
                        isDark: isDark,
                        reduceMotion: reduceMotion
                    ) {
                        onSelectMetric(.cost)
                    }

                    UsageVerticalHairline(isDark: isDark)

                    UsageHeroMetricTileButton(
                        label: l10n.usageHeroTotalRequestsTitle,
                        tooltip: nil,
                        primaryValue: UsageViewModel.formatExactInteger(Int64(metrics.totalRequests)),
                        primaryColor: HimalayaColor.textPrimary(isDark),
                        accentBarColor: theme.accent,
                        isSelected: activeMetric == .requests,
                        isDark: isDark,
                        reduceMotion: reduceMotion
                    ) {
                        onSelectMetric(.requests)
                    }

                    UsageVerticalHairline(isDark: isDark)

                    UsageHeroMetricTileButton(
                        label: l10n.usageHeroRealTokensTitle,
                        tooltip: l10n.usageHeroRealTokensTooltip,
                        primaryValue: UsageViewModel.formatCCSwitchTokens(metrics.totalTokens),
                        primaryColor: HimalayaColor.textPrimary(isDark),
                        accentBarColor: theme.accent,
                        isSelected: activeMetric == .tokens,
                        isDark: isDark,
                        reduceMotion: reduceMotion
                    ) {
                        onSelectMetric(.tokens)
                    }

                    UsageVerticalHairline(isDark: isDark)

                    UsageHeroMetricTileButton(
                        label: l10n.usageHeroCacheHitRateTitle,
                        tooltip: l10n.usageHeroCacheHitRateTooltip,
                        primaryValue: UsageViewModel.formatCCSwitchHitRate(metrics.overallCacheHitRate),
                        primaryColor: cacheValueColor,
                        accentBarColor: HimalayaColor.statusGreen(isDark),
                        isSelected: activeMetric == .hitRate,
                        isDark: isDark,
                        reduceMotion: reduceMotion
                    ) {
                        onSelectMetric(.hitRate)
                    }
                }

                // Centered expandable 4-column token breakdown drawer toggle (CC Switch style)
                ZStack {
                    Rectangle()
                        .fill(HimalayaColor.borderSubtle(isDark))
                        .frame(height: 1)

                    UsageTokenBreakdownToggleButton(
                        isExpanded: breakdownState == .expanded,
                        helpText: l10n.usageTokenBreakdownExpandHelp,
                        action: onToggleBreakdown
                    )
                }

                if breakdownState == .expanded {
                    HStack(spacing: 0) {
                        UsageTokenBreakdownCell(
                            label: l10n.usageTokenBreakdownFreshInput,
                            compactValue: UsageViewModel.formatCCSwitchTokens(metrics.totalInputTokens),
                            exactValue: UsageViewModel.formatExactInteger(metrics.totalInputTokens),
                            isDark: isDark
                        )
                        UsageVerticalHairline(isDark: isDark)
                        UsageTokenBreakdownCell(
                            label: l10n.usageTokenBreakdownOutput,
                            compactValue: UsageViewModel.formatCCSwitchTokens(metrics.totalOutputTokens),
                            exactValue: UsageViewModel.formatExactInteger(metrics.totalOutputTokens),
                            isDark: isDark
                        )
                        UsageVerticalHairline(isDark: isDark)
                        UsageTokenBreakdownCell(
                            label: l10n.usageTokenBreakdownCacheWrite,
                            compactValue: UsageViewModel.formatCCSwitchTokens(metrics.totalCacheWriteTokens),
                            exactValue: UsageViewModel.formatExactInteger(metrics.totalCacheWriteTokens),
                            isDark: isDark
                        )
                        UsageVerticalHairline(isDark: isDark)
                        UsageTokenBreakdownCell(
                            label: l10n.usageTokenBreakdownCacheRead,
                            compactValue: UsageViewModel.formatCCSwitchTokens(metrics.totalCacheReadTokens),
                            exactValue: UsageViewModel.formatExactInteger(metrics.totalCacheReadTokens),
                            isDark: isDark
                        )
                    }
                    .padding(.vertical, 4)
                    .background(
                        HimalayaColor.inputSurface(isDark),
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                    )
                }

                // Embedded interactive hourly/daily trend chart
                UsageTrendChartView(
                    series: trendSeries,
                    style: chartStyle,
                    l10n: l10n,
                    onSelectStyle: onSelectChartStyle
                )
            }
            .padding(.vertical, 4)
        }
    }
}

private struct UsageHeroMetricTileButton: View {
    let label: String
    let tooltip: String?
    let primaryValue: String
    let primaryColor: Color
    let accentBarColor: Color
    let isSelected: Bool
    let isDark: Bool
    let reduceMotion: Bool
    let action: @MainActor () -> Void

    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)

        Button {
            HimalayaHaptics.snap()
            action()
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 3) {
                    Text(label)
                        .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(
                            isSelected
                                ? HimalayaColor.textPrimary(isDark)
                                : HimalayaColor.textSecondary(isDark)
                        )
                        .lineLimit(1)
                        .minimumScaleFactor(0.84)

                    if tooltip != nil {
                        HimalayaIcon("questionmark.circle", size: 10.5)
                            .foregroundStyle(HimalayaColor.textTertiary(isDark))
                            .accessibilityHidden(true)
                    }
                }

                Text(verbatim: primaryValue)
                    .font(.system(size: 21, weight: .semibold))
                    .monospacedDigit()
                    .contentTransition(reduceMotion ? .identity : .numericText())
                    .foregroundStyle(primaryColor)
                    .lineLimit(1)
                    .minimumScaleFactor(0.78)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                isHovered ? HimalayaColor.hoverNeutral(isDark) : Color.clear,
                in: shape
            )
            .overlay(alignment: .bottom) {
                if isSelected {
                    Capsule(style: .circular)
                        .fill(accentBarColor)
                        .frame(height: 2.5)
                        .padding(.horizontal, 9)
                }
            }
            .overlay(HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused))
            .frame(minHeight: HimalayaHitTarget.minimum)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .focused($isFocused)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .help(tooltip ?? label)
        .onHover { isHovered = $0 }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }
}

private struct UsageTokenBreakdownToggleButton: View {
    let isExpanded: Bool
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
            HimalayaIcon(isExpanded ? "chevron.up" : "chevron.down", size: 10)
                .foregroundStyle(HimalayaColor.textSecondary(isDark))
                .frame(width: 22, height: 22)
                .background(
                    isHovered ? HimalayaColor.controlSurfaceHover(isDark) : HimalayaColor.cardSurface(isDark),
                    in: shape
                )
                .overlay(
                    ZStack {
                        shape.strokeBorder(HimalayaColor.borderSubtle(isDark), lineWidth: 1)
                        HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused)
                    }
                )
                .frame(minWidth: 32, minHeight: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .focused($isFocused)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isExpanded)
        .help(helpText)
        .accessibilityLabel(helpText)
        .onHover { isHovered = $0 }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }
}

private struct UsageTokenBreakdownCell: View {
    let label: String
    let compactValue: String
    let exactValue: String
    let isDark: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(HimalayaColor.textSecondary(isDark))
                .lineLimit(1)
            Text(verbatim: compactValue)
                .font(.system(size: 15, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(HimalayaColor.textPrimary(isDark))
                .lineLimit(1)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .help("\(label): \(exactValue)")
    }
}

private struct UsageVerticalHairline: View {
    let isDark: Bool

    var body: some View {
        Rectangle()
            .fill(HimalayaColor.borderSubtle(isDark))
            .frame(width: 1, height: 38)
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
        let reqCount = viewModel.heroMetrics.totalRequests
        let modelCount = viewModel.availableRequestModels.count
        let tabOptions: [HimalayaSegmentedOption<UsageViewTab>] = [
            HimalayaSegmentedOption(.requests, title: "\(l10n.usageTabRequestLogsTitle) (\(reqCount))"),
            HimalayaSegmentedOption(.models, title: "\(l10n.usageTabModelsShortTitle) (\(modelCount))")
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
                .frame(maxWidth: .infinity, alignment: .topLeading)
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
        .frame(maxWidth: .infinity, alignment: .topLeading)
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

            UsageRequestColumnsMenuButton(
                visibleColumns: viewModel.visibleRequestColumns,
                l10n: l10n,
                onToggleColumn: { column in
                    viewModel.toggleRequestColumn(column)
                },
                onResetColumns: {
                    viewModel.resetRequestColumns()
                }
            )
        }
    }
}

private struct UsageRequestColumnsMenuButton: View {
    let visibleColumns: Set<UsageRequestColumnID>
    let l10n: L10n
    let onToggleColumn: @MainActor (UsageRequestColumnID) -> Void
    let onResetColumns: @MainActor () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    var body: some View {
        let isDark = colorScheme == .dark
        let increasedContrast = colorSchemeContrast == .increased
        let shape = RoundedRectangle(cornerRadius: HimalayaRadius.control, style: .continuous)
        let toggleableColumns = UsageRequestColumnID.allCases.filter(\.isToggleable)

        Menu {
            ForEach(toggleableColumns) { @Sendable col in
                UsageColumnToggleMenuItem(
                    label: l10n.usageRequestColumnLabel(col),
                    isSelected: visibleColumns.contains(col),
                    onToggle: { onToggleColumn(col) }
                )
            }
            Divider()
            Button(l10n.usageColumnsResetLabel) {
                onResetColumns()
            }
        } label: {
            HStack(spacing: 5) {
                HimalayaIcon("slider.horizontal.3", size: 11.5)
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
                    .accessibilityHidden(true)
                Text(l10n.usageColumnsMenuLabel)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                    .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, 10)
            .frame(height: HimalayaControlHeight.standard)
            .background(
                isHovered ? HimalayaColor.controlSurfaceHover(isDark) : HimalayaColor.controlSurface(isDark),
                in: shape
            )
            .overlay(
                ZStack {
                    shape.strokeBorder(
                        HimalayaColor.borderControl(isDark, increasedContrast: increasedContrast),
                        lineWidth: 1
                    )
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
        .help(l10n.usageColumnsMenuTitle)
        .accessibilityLabel(l10n.usageColumnsMenuTitle)
        .onHover { isHovered = $0 }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }
}

private struct UsageColumnToggleMenuItem: View {
    let label: String
    let isSelected: Bool
    let onToggle: @MainActor @Sendable () -> Void

    nonisolated init(
        label: String,
        isSelected: Bool,
        onToggle: @escaping @MainActor @Sendable () -> Void
    ) {
        self.label = label
        self.isSelected = isSelected
        self.onToggle = onToggle
    }

    var body: some View {
        Button {
            onToggle()
        } label: {
            if isSelected {
                Label(label, systemImage: "checkmark")
            } else {
                Text(verbatim: label)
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

// MARK: - Per-Request Virtualized Card (CC Switch Multi-Column Table)

private struct UsageRequestsCardContentView: View {
    let viewModel: UsageViewModel
    let l10n: L10n
    let isDark: Bool
    let theme: HimalayaTheme
    let isWindowActive: Bool

    @State private var tableLayoutMode: UsageRequestTableLayoutMode = .wideSingleLine

    var body: some View {
        let requests = viewModel.filteredRequests
        let totalInWindow = viewModel.heroMetrics.totalRequests
        let hasAnyInWindow = viewModel.hasRequestsInWindow
        let isFiltering = viewModel.requestQueryState.isFiltering
        let orderedColumns = UsageRequestTableColumns.orderedVisibleColumns(from: viewModel.visibleRequestColumns)
        let idealTableHeight = min(
            max(
                CGFloat(requests.count) * tableLayoutMode.rowHeight
                    + UsageRequestTableColumns.headerHeight
                    + 6,
                190
            ),
            480
        )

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
                        .frame(maxWidth: .infinity, minHeight: 180)
                        .transition(.identity)
                    } else if requests.isEmpty {
                        Color.clear
                            .frame(maxWidth: .infinity, minHeight: 180)
                            .transition(.identity)
                    } else {
                        UsageRequestTableView(
                            requests: requests,
                            dataRevision: viewModel.requestDataRevision,
                            scrollToTopToken: viewModel.requestScrollToTopToken,
                            selectedKey: viewModel.selectedRequestKey,
                            visibleColumns: viewModel.visibleRequestColumns,
                            layoutMode: tableLayoutMode,
                            activeSortKey: viewModel.requestSortKey,
                            referenceDate: viewModel.effectiveReferenceDate,
                            theme: theme,
                            isWindowActive: isWindowActive,
                            l10n: l10n,
                            onSelectSortKey: { key in
                                viewModel.selectRequestSortKey(key)
                            },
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
                        .frame(maxWidth: .infinity)
                        .frame(height: idealTableHeight)
                        .transition(.identity)

                        HimalayaRowDivider()

                        HStack(spacing: 8) {
                            Text(verbatim: l10n.usageRecordCountFooter(requests.count, total: totalInWindow))
                                .font(.system(size: 11, weight: .medium))
                                .monospacedDigit()
                                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                            Spacer(minLength: 8)
                        }
                        .padding(.horizontal, 10)
                        .padding(.top, 8)
                        .padding(.bottom, 2)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .onGeometryChange(for: UsageRequestTableLayoutMode.self) { proxy in
                    UsageRequestTableColumns.layoutMode(
                        for: orderedColumns,
                        availableWidth: proxy.size.width
                    )
                } action: { nextMode in
                    if tableLayoutMode != nextMode {
                        tableLayoutMode = nextMode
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
                    title: l10n.usageColSpeedShort,
                    isActive: activeSortKey == .estimatedSpeedDescending || activeSortKey == .decodeSpeedDescending,
                    alignment: .trailing
                ) {
                    onSelectSort(.estimatedSpeedDescending)
                }
                .frame(width: UsageTableColumns.speedWidth, alignment: .trailing)

                UsageSortHeaderButton(
                    title: l10n.usageColHitRateShort,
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
                    // Column 2: CC Switch Estimated Speed + Median First-Token Time
                    VStack(alignment: .trailing, spacing: 3) {
                        Text(verbatim: row.estimatedSpeedText)
                            .font(.system(size: 11.5, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(HimalayaColor.textPrimary(isDark))
                            .lineLimit(1)

                        Text(verbatim: row.ccSwitchTTFTText)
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

import Foundation
import HimalayaCore
import HimalayaDesign
import SwiftUI

// MARK: - Main Usage Workspace Module View

public struct UsageModuleView: View {
    @Bindable public var viewModel: UsageViewModel
    public let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme

    public init(viewModel: UsageViewModel, l10n: L10n) {
        self.viewModel = viewModel
        self.l10n = l10n
    }

    public var body: some View {
        let isDark = colorScheme == .dark
        let snapshot = viewModel.snapshot
        let rowSnapshots = buildRowSnapshots(models: viewModel.sortedModels)

        HimalayaScrollView {
            VStack(alignment: .leading, spacing: 18) {
                UsageHeaderSectionView(viewModel: viewModel, l10n: l10n)

                UsageHeroMetricStripView(snapshot: snapshot, l10n: l10n)

                UsageModelsTableSectionView(
                    rows: rowSnapshots,
                    activeSortKey: viewModel.sortKey,
                    selectedTimeRange: viewModel.selectedTimeRange,
                    isInitialScanning: viewModel.telemetryMachine.snapshotPresence == .none
                        && viewModel.isScanSpinnerVisible,
                    isScanning: viewModel.isScanning,
                    isScanConfirmed: viewModel.isScanConfirmed,
                    l10n: l10n,
                    isDark: isDark,
                    onSelectSort: { key in
                        viewModel.selectSortKey(key)
                    },
                    onRescan: {
                        viewModel.manualRescan()
                    },
                    onShowAllRange: {
                        viewModel.selectedTimeRange = .all
                    }
                )

                ReservedErrorSlot(message: viewModel.localizedScanErrorBanner(l10n: l10n))
            }
            .padding(.horizontal, 28)
            .padding(.top, 14)
            .padding(.bottom, 22)
            .frame(maxWidth: 720, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
    }

    /// Pre-computes all formatted strings, fractions, tones, and hover-detail snapshots on `@MainActor`
    /// BEFORE entering `ForEach`, guaranteeing zero `@MainActor` executor checks on the DisplayLink thread.
    private func buildRowSnapshots(models: [ModelUsageSummary]) -> [UsageModelRowSnapshot] {
        var result: [UsageModelRowSnapshot] = []
        result.reserveCapacity(models.count)

        for (index, model) in models.enumerated() {
            let resolvedPricing = viewModel.resolvedPricing(for: model)
            let isUnpriced = !model.costProvenance.isPriced || model.totalCostUSD == nil
            let provenanceShort: String = if let tier = model.costProvenance.sourceTier {
                l10n.usageSourceTierShort(tier)
            } else {
                l10n.usageUnpricedShort
            }
            let provenanceFull: String = if let tier = model.costProvenance.sourceTier {
                l10n.usageSourceTierLabel(tier)
            } else {
                l10n.usageUnpricedShort
            }

            let cacheTone = UsageCacheTone.classify(model.cacheHitRate)
            let cacheFraction: Double? = model.cacheHitRate.map { min(max($0, 0.0), 1.0) }
            let ttftFormatted = UsageViewModel.formatLatencyMs(model.medianTTFTMs)
            let ttftDisplay = model.medianTTFTMs != nil ? "TTFT \(ttftFormatted)" : "—"

            let inCompact = UsageViewModel.formatCompactTokens(model.inputTokens)
            let outCompact = UsageViewModel.formatCompactTokens(model.outputTokens)
            let cacheRCompact = UsageViewModel.formatCompactTokens(model.cacheReadTokens)

            let rateItems = buildRateLines(resolvedPricing: resolvedPricing)
            let aboveTierSummary = buildAboveTierSummary(resolvedPricing: resolvedPricing)

            let detail = UsageModelDetailSnapshot(
                displayName: model.displayName,
                canonicalFamilyID: model.canonicalFamilyID,
                sourceLabel: l10n.usageDetailSource,
                sourceValue: provenanceFull,
                unitRatesHeader: l10n.usageDetailUnitRates,
                rateLines: rateItems,
                aboveTierLabel: aboveTierSummary != nil ? l10n.usageDetailAboveTier : nil,
                aboveTierValue: aboveTierSummary,
                unpricedHint: isUnpriced ? l10n.usageDetailUnpricedHint : nil,
                telemetryHeader: l10n.usageDetailTelemetry,
                requestsLabel: l10n.usageColRequests,
                requestsValue: UsageViewModel.formatExactInteger(Int64(model.requestCount)),
                inputLabel: l10n.usageDetailInput,
                inputValue: UsageViewModel.formatExactInteger(model.inputTokens),
                outputLabel: l10n.usageDetailOutput,
                outputValue: UsageViewModel.formatExactInteger(model.outputTokens),
                thinkingLabel: model.thinkingTokens > 0 ? l10n.usageDetailThinking : nil,
                thinkingValue: model.thinkingTokens > 0
                    ? UsageViewModel.formatExactInteger(model.thinkingTokens)
                    : nil,
                cacheReadLabel: l10n.usageDetailCacheRead,
                cacheReadValue: UsageViewModel.formatExactInteger(model.cacheReadTokens),
                cacheWriteLabel: model.cacheWriteTokens > 0 ? l10n.usageDetailCacheWrite5m : nil,
                cacheWriteValue: model.cacheWriteTokens > 0
                    ? UsageViewModel.formatExactInteger(model.cacheWriteTokens)
                    : nil,
                decodeSpeedLabel: l10n.usageMethodologyDecodeTitle,
                decodeSpeedValue: UsageViewModel.formatSpeedWithUnit(model.decodeTokensPerSecond),
                e2eSpeedLabel: l10n.usageDetailE2ESpeed,
                e2eSpeedValue: UsageViewModel.formatSpeedWithUnit(model.e2eTokensPerSecond),
                ttftLabel: l10n.usageMethodologyTTFTTitle,
                ttftValue: ttftFormatted
            )

            let row = UsageModelRowSnapshot(
                id: model.canonicalFamilyID,
                displayName: model.displayName,
                requestsSubtitle: "\(model.requestCount) \(l10n.usageRequestsShort)",
                isUnpriced: isUnpriced,
                unpricedShortLabel: l10n.usageUnpricedShort,
                hasHistoricalRateBadge: model.costProvenance.sourceTier == .rateSchedule,
                decodeSpeedText: UsageViewModel.formatSpeedWithUnit(model.decodeTokensPerSecond),
                ttftText: ttftDisplay,
                cacheHitText: UsageViewModel.formatCacheHitRate(model.cacheHitRate),
                cacheFillFraction: cacheFraction,
                cacheTone: cacheTone,
                totalTokensText: UsageViewModel.formatCompactTokens(model.totalTokens),
                tokenBreakdownText: "\(inCompact) / \(outCompact) / \(cacheRCompact)",
                costText: UsageViewModel.formatCostUSD(model.totalCostUSD),
                provenanceShortText: provenanceShort,
                showTopDivider: index > 0,
                detail: detail
            )
            result.append(row)
        }

        return result
    }

    private func buildRateLines(resolvedPricing: ResolvedModelPricing?) -> [UsageRateLineSnapshot] {
        guard let pricing = resolvedPricing else {
            return []
        }
        let rates = pricing.baseRates
        var lines: [UsageRateLineSnapshot] = [
            UsageRateLineSnapshot(
                label: l10n.usageDetailInput,
                value: UsageViewModel.formatRatePerMillion(rates.inputPerMillion)
            ),
            UsageRateLineSnapshot(
                label: l10n.usageDetailOutput,
                value: UsageViewModel.formatRatePerMillion(rates.outputPerMillion)
            )
        ]
        if let cacheRead = rates.cacheReadPerMillion {
            lines.append(
                UsageRateLineSnapshot(
                    label: l10n.usageDetailCacheRead,
                    value: UsageViewModel.formatRatePerMillion(cacheRead)
                )
            )
        }
        if let cacheWrite5m = rates.cacheWrite5mPerMillion {
            lines.append(
                UsageRateLineSnapshot(
                    label: l10n.usageDetailCacheWrite5m,
                    value: UsageViewModel.formatRatePerMillion(cacheWrite5m)
                )
            )
        }
        if let cacheWrite1h = rates.cacheWrite1hPerMillion {
            lines.append(
                UsageRateLineSnapshot(
                    label: l10n.usageDetailCacheWrite1h,
                    value: UsageViewModel.formatRatePerMillion(cacheWrite1h)
                )
            )
        }
        return lines
    }

    private func buildAboveTierSummary(resolvedPricing: ResolvedModelPricing?) -> String? {
        guard let pricing = resolvedPricing, let above = pricing.aboveThreshold else {
            return nil
        }
        let threshold = pricing.contextThresholdTokens ?? UsageAggregator.defaultContextThresholdTokens
        let thresholdLabel = UsageViewModel.formatCompactTokens(threshold)
        let inRate = UsageViewModel.formatRatePerMillion(above.inputPerMillion)
        let outRate = UsageViewModel.formatRatePerMillion(above.outputPerMillion)
        return ">\(thresholdLabel): \(inRate) / \(outRate)"
    }
}

// MARK: - Header & Control Strip

private struct UsageHeaderSectionView: View {
    @Bindable var viewModel: UsageViewModel
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark
        let timeRangeOptions: [HimalayaSegmentedOption<UsageTimeRange>] = [
            HimalayaSegmentedOption(.day24h, title: l10n.usageRange24H),
            HimalayaSegmentedOption(.days7, title: l10n.usageRange7D),
            HimalayaSegmentedOption(.days30, title: l10n.usageRange30D),
            HimalayaSegmentedOption(.all, title: l10n.usageRangeAll)
        ]

        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                HStack(spacing: 2) {
                    HStack(spacing: 9) {
                        UsageModuleMark(size: 20, isSelected: true)

                        Text(l10n.moduleUsage)
                            .font(.system(size: 22, weight: .bold))
                            .foregroundStyle(HimalayaColor.textPrimary(isDark))
                            .fixedSize(horizontal: true, vertical: false)
                    }

                    UsageMethodologyTrigger(l10n: l10n)
                }

                Spacer(minLength: 8)

                UsagePricingStatusBadge(
                    tone: viewModel.pricingBadgeTone,
                    text: viewModel.pricingStatusPillText(l10n: l10n),
                    isSpinnerVisible: viewModel.isPricingSpinnerVisible,
                    tooltip: viewModel.pricingStatusTooltip(l10n: l10n)
                )
            }

            HStack(spacing: 8) {
                HimalayaSegmentedControl(
                    options: timeRangeOptions,
                    selection: $viewModel.selectedTimeRange
                )

                Spacer(minLength: 8)

                HStack(spacing: 6) {
                    HimalayaSecondaryButton(
                        l10n.usageRefreshPrices,
                        systemImage: "arrow.triangle.2.circlepath",
                        isLoading: viewModel.isRefreshingPrices,
                        isConfirmed: viewModel.isPricingRefreshConfirmed
                    ) {
                        viewModel.manualRefreshPrices()
                    }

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
        }
    }
}

private struct UsagePricingStatusBadge: View {
    let tone: StatusDotTone
    let text: String
    let isSpinnerVisible: Bool
    let tooltip: String

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark
        let shape = Capsule(style: .circular)
        let dotColor: Color = switch tone {
        case .green: HimalayaColor.statusGreen(isDark)
        case .amber: HimalayaColor.statusAmber(isDark)
        case .red: HimalayaColor.statusRed(isDark)
        case .neutral: HimalayaColor.textTertiary(isDark)
        }

        HStack(spacing: 6) {
            ZStack {
                if isSpinnerVisible {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.70)
                } else {
                    Circle()
                        .fill(dotColor)
                        .frame(width: 6, height: 6)
                }
            }
            .frame(width: 10, height: 10)

            Text(verbatim: text)
                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(HimalayaColor.textSecondary(isDark))
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .frame(height: HimalayaControlHeight.badge)
        .background(HimalayaColor.segmentedTrack(isDark), in: shape)
        .overlay(shape.strokeBorder(HimalayaColor.borderSubtle(isDark), lineWidth: 1))
        .help(tooltip)
    }
}

// MARK: - Progressive Disclosure: Telemetry & Pricing Methodology Trigger

private struct UsageMethodologyTrigger: View {
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme
    @State private var triggerState: PopoverTriggerState = .idle
    @State private var isHovered = false

    var body: some View {
        let isDark = colorScheme == .dark
        let shape = RoundedRectangle(cornerRadius: HimalayaRadius.control, style: .continuous)

        Button(action: handleClick) {
            HimalayaIcon("questionmark.circle", size: 13.5)
                .foregroundStyle(
                    triggerState.isPresented || isHovered
                        ? HimalayaColor.textPrimary(isDark)
                        : HimalayaColor.textTertiary(isDark)
                )
                .frame(width: HimalayaControlHeight.standard, height: HimalayaControlHeight.standard)
                .background(
                    isHovered ? HimalayaColor.hoverNeutral(isDark) : Color.clear,
                    in: shape
                )
                .overlay(
                    shape.strokeBorder(
                        isHovered ? HimalayaColor.borderSubtle(isDark) : Color.clear,
                        lineWidth: 1
                    )
                )
                .frame(minWidth: HimalayaHitTarget.minimum, minHeight: HimalayaHitTarget.minimum)
                .contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .focusEffectDisabled()
        .accessibilityLabel(l10n.usageMethodologyTitle)
        .onHover(perform: handleHover)
        .popover(isPresented: $triggerState.isPresented, arrowEdge: .bottom) {
            UsageMethodologyPopoverCard(l10n: l10n, accent: theme.accent)
        }
    }

    private func handleClick() {
        HimalayaHaptics.tap()
        triggerState.handle(.clickToggled)
    }

    private func handleHover(_ hovering: Bool) {
        isHovered = hovering
        triggerState.handle(.hoverChanged(hovering))
    }
}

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
                Text(l10n.usageMethodologyPrivacyDetail)
                    .font(.system(size: 11))
                    .foregroundStyle(Color.white.opacity(0.74))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .frame(width: 284)
        .background(Color(red: 0.085, green: 0.095, blue: 0.120))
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

private struct UsageHeroMetricStripView: View {
    let snapshot: UsageAggregateSnapshot
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark
        let cacheTone = UsageCacheTone.classify(snapshot.overallCacheHitRate)
        let cacheValueColor = UsageColorStyle.cacheColor(for: cacheTone, isDark: isDark)
        let cacheToneLabel: String = switch cacheTone {
        case .warm: l10n.usageCacheWarm
        case .partial: l10n.usageCachePartial
        case .cold: l10n.usageCacheCold
        case .unavailable: "—"
        }

        let inCompact = UsageViewModel.formatCompactTokens(snapshot.totalInputTokens)
        let outCompact = UsageViewModel.formatCompactTokens(snapshot.totalOutputTokens)
        let cacheCompact = UsageViewModel.formatCompactTokens(snapshot.totalCacheReadTokens)

        let costSecondary: String = if snapshot.hasUnpricedTurns {
            "\(snapshot.totalRequests) \(l10n.usageRequestsShort) · +\(snapshot.unpricedRequests) \(l10n.usageUnpricedShort)"
        } else {
            "\(snapshot.totalRequests) \(l10n.usageRequestsShort)"
        }

        let cacheSecondary: String = if snapshot.overallCacheHitRate != nil {
            "\(cacheToneLabel) · \(cacheCompact)"
        } else {
            "—"
        }

        let ttftText = UsageViewModel.formatLatencyMs(snapshot.medianTTFTMs)
        let speedSecondary = snapshot.medianTTFTMs != nil ? "TTFT \(ttftText)" : "TTFT —"

        let tokenTooltip = "\(l10n.usageDetailInput): \(UsageViewModel.formatExactInteger(snapshot.totalInputTokens)) · \(l10n.usageDetailOutput): \(UsageViewModel.formatExactInteger(snapshot.totalOutputTokens)) · \(l10n.usageDetailCacheRead): \(UsageViewModel.formatExactInteger(snapshot.totalCacheReadTokens))"

        ConcentricCard {
            HStack(spacing: 0) {
                UsageHeroMetricCell(
                    label: l10n.usageMetricCost,
                    primaryValue: UsageViewModel.formatCostUSD(snapshot.totalCostUSD),
                    primaryUnit: nil,
                    primaryColor: HimalayaColor.textPrimary(isDark),
                    secondaryValue: costSecondary,
                    secondaryColor: snapshot.hasUnpricedTurns
                        ? HimalayaColor.statusAmber(isDark)
                        : HimalayaColor.textTertiary(isDark),
                    isDark: isDark
                )

                UsageVerticalHairline(isDark: isDark)

                UsageHeroMetricCell(
                    label: l10n.usageMetricTokens,
                    primaryValue: UsageViewModel.formatCompactTokens(snapshot.totalTokens),
                    primaryUnit: nil,
                    primaryColor: HimalayaColor.textPrimary(isDark),
                    secondaryValue: "\(inCompact) / \(outCompact) / \(cacheCompact)",
                    secondaryColor: HimalayaColor.textTertiary(isDark),
                    isDark: isDark
                )
                .help(tokenTooltip)

                UsageVerticalHairline(isDark: isDark)

                UsageHeroMetricCell(
                    label: l10n.usageMetricCacheHit,
                    primaryValue: UsageViewModel.formatCacheHitRate(snapshot.overallCacheHitRate),
                    primaryUnit: nil,
                    primaryColor: cacheValueColor,
                    secondaryValue: cacheSecondary,
                    secondaryColor: HimalayaColor.textTertiary(isDark),
                    isDark: isDark
                )

                UsageVerticalHairline(isDark: isDark)

                UsageHeroMetricCell(
                    label: l10n.usageMetricSpeed,
                    primaryValue: UsageViewModel.formatSpeedNumber(snapshot.weightedDecodeTokensPerSecond),
                    primaryUnit: snapshot.weightedDecodeTokensPerSecond != nil ? "tok/s" : nil,
                    primaryColor: HimalayaColor.textPrimary(isDark),
                    secondaryValue: speedSecondary,
                    secondaryColor: HimalayaColor.textTertiary(isDark),
                    isDark: isDark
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
    static let speedWidth: CGFloat = 86
    static let cacheWidth: CGFloat = 66
    static let tokensWidth: CGFloat = 100
    static let costWidth: CGFloat = 72
    static let spacing: CGFloat = 6
}

private struct UsageRateLineSnapshot: Sendable, Equatable {
    let label: String
    let value: String
}

private struct UsageModelDetailSnapshot: Sendable, Equatable {
    let displayName: String
    let canonicalFamilyID: String
    let sourceLabel: String
    let sourceValue: String
    let unitRatesHeader: String
    let rateLines: [UsageRateLineSnapshot]
    let aboveTierLabel: String?
    let aboveTierValue: String?
    let unpricedHint: String?
    let telemetryHeader: String
    let requestsLabel: String
    let requestsValue: String
    let inputLabel: String
    let inputValue: String
    let outputLabel: String
    let outputValue: String
    let thinkingLabel: String?
    let thinkingValue: String?
    let cacheReadLabel: String
    let cacheReadValue: String
    let cacheWriteLabel: String?
    let cacheWriteValue: String?
    let decodeSpeedLabel: String
    let decodeSpeedValue: String
    let e2eSpeedLabel: String
    let e2eSpeedValue: String
    let ttftLabel: String
    let ttftValue: String
}

private struct UsageModelRowSnapshot: Identifiable, Sendable, Equatable {
    let id: String
    let displayName: String
    let requestsSubtitle: String
    let isUnpriced: Bool
    let unpricedShortLabel: String
    let hasHistoricalRateBadge: Bool
    let decodeSpeedText: String
    let ttftText: String
    let cacheHitText: String
    let cacheFillFraction: Double?
    let cacheTone: UsageCacheTone
    let totalTokensText: String
    let tokenBreakdownText: String
    let costText: String
    let provenanceShortText: String
    let showTopDivider: Bool
    let detail: UsageModelDetailSnapshot
}

private struct UsageModelsTableSectionView: View {
    let rows: [UsageModelRowSnapshot]
    let activeSortKey: UsageModelSortKey
    let selectedTimeRange: UsageTimeRange
    let isInitialScanning: Bool
    let isScanning: Bool
    let isScanConfirmed: Bool
    let l10n: L10n
    let isDark: Bool
    let onSelectSort: @MainActor (UsageModelSortKey) -> Void
    let onRescan: @MainActor () -> Void
    let onShowAllRange: @MainActor () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HimalayaSectionHeader(index: "01", title: l10n.usageSectionModels)

            ConcentricCard {
                if isInitialScanning {
                    VStack(spacing: 10) {
                        ProgressView()
                            .controlSize(.small)
                        Text(l10n.usageScanning)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(HimalayaColor.textSecondary(isDark))
                    }
                    .frame(maxWidth: .infinity, minHeight: 148)
                } else if rows.isEmpty {
                    VStack(spacing: 12) {
                        UsageModuleMark(size: 28, isSelected: false)

                        Text(l10n.usageEmptyWindow)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(HimalayaColor.textSecondary(isDark))

                        HStack(spacing: 8) {
                            if selectedTimeRange != .all {
                                HimalayaSecondaryButton(
                                    l10n.usageShowAllRange,
                                    systemImage: "calendar"
                                ) {
                                    onShowAllRange()
                                }
                            }

                            HimalayaSecondaryButton(
                                l10n.rescan,
                                systemImage: "arrow.clockwise",
                                isLoading: isScanning,
                                isConfirmed: isScanConfirmed
                            ) {
                                onRescan()
                            }
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 28)
                } else {
                    UsageTableHeaderRowView(
                        activeSortKey: activeSortKey,
                        l10n: l10n,
                        isDark: isDark,
                        onSelectSort: onSelectSort
                    )

                    HimalayaRowDivider()

                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(rows) { @Sendable row in
                            UsageModelRowView(row: row, isDark: isDark)
                        }
                    }
                }
            }
        }
    }
}

private struct UsageTableHeaderRowView: View {
    let activeSortKey: UsageModelSortKey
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
            .frame(maxWidth: .infinity, alignment: .leading)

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

            UsageSortHeaderButton(
                title: l10n.usageColTokens,
                isActive: activeSortKey == .tokensDescending,
                alignment: .trailing
            ) {
                onSelectSort(.tokensDescending)
            }
            .frame(width: UsageTableColumns.tokensWidth, alignment: .trailing)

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
    @Environment(\.himalayaTheme) private var theme
    @State private var isHovered = false

    var body: some View {
        let isDark = colorScheme == .dark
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

                if isActive {
                    HimalayaIcon("chevron.down", size: 8.5)
                        .foregroundStyle(theme.accent)
                }
            }
            .padding(.horizontal, 6)
            .frame(height: HimalayaControlHeight.standard, alignment: alignment)
            .background(
                isHovered ? HimalayaColor.hoverNeutral(isDark) : Color.clear,
                in: shape
            )
            .overlay(
                shape.strokeBorder(
                    isHovered ? HimalayaColor.borderSubtle(isDark) : Color.clear,
                    lineWidth: 1
                )
            )
            .frame(minHeight: HimalayaHitTarget.minimum)
            .contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .focusEffectDisabled()
        .accessibilityAddTraits(isActive ? .isSelected : [])
        .onHover { isHovered = $0 }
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

    nonisolated init(row: UsageModelRowSnapshot, isDark: Bool) {
        self.row = row
        self.isDark = isDark
    }

    nonisolated static func == (lhs: UsageModelRowView, rhs: UsageModelRowView) -> Bool {
        lhs.row == rhs.row && lhs.isDark == rhs.isDark
    }

    var body: some View {
        let cacheColor = UsageColorStyle.cacheColor(for: row.cacheTone, isDark: isDark)

        VStack(alignment: .leading, spacing: 0) {
            if row.showTopDivider {
                HimalayaRowDivider()
            }

            HStack(spacing: UsageTableColumns.spacing) {
                // Column 1: Model display name & provenance/requests subtitle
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
                .frame(maxWidth: .infinity, alignment: .leading)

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

                // Column 4: Total Tokens + In / Out / Cache R Breakdown
                VStack(alignment: .trailing, spacing: 3) {
                    Text(verbatim: row.totalTokensText)
                        .font(.system(size: 11.5, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(HimalayaColor.textPrimary(isDark))
                        .lineLimit(1)

                    Text(verbatim: row.tokenBreakdownText)
                        .font(.system(size: 10, weight: .regular))
                        .monospacedDigit()
                        .foregroundStyle(HimalayaColor.textTertiary(isDark))
                        .lineLimit(1)
                        .minimumScaleFactor(0.84)
                }
                .frame(width: UsageTableColumns.tokensWidth, alignment: .trailing)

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
    }
}

private struct UsageModelCostDisclosureTrigger: View {
    let costText: String
    let isUnpriced: Bool
    let detail: UsageModelDetailSnapshot
    let isDark: Bool

    @Environment(\.himalayaTheme) private var theme
    @State private var triggerState: PopoverTriggerState = .idle
    @State private var isHovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: HimalayaRadius.control, style: .continuous)
        let activeHighlight = isHovered || triggerState.isPresented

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
                    shape.strokeBorder(
                        activeHighlight ? HimalayaColor.borderSubtle(isDark) : Color.clear,
                        lineWidth: 1
                    )
                )
                .frame(minHeight: HimalayaHitTarget.minimum)
                .contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .focusEffectDisabled()
        .accessibilityLabel("\(detail.displayName) \(costText)")
        .onHover(perform: handleHover)
        .popover(isPresented: $triggerState.isPresented, arrowEdge: .trailing) {
            UsageModelDetailPopoverCard(detail: detail, accent: theme.accent)
        }
    }

    private func handleClick() {
        HimalayaHaptics.tap()
        triggerState.handle(.clickToggled)
    }

    private func handleHover(_ hovering: Bool) {
        isHovered = hovering
        triggerState.handle(.hoverChanged(hovering))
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

            // Unit rates ($/1M)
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
                    if let first = detail.rateLines.first {
                        UsagePopoverKeyValueRow(label: first.label, value: first.value)
                    }
                    if detail.rateLines.count > 1 {
                        UsagePopoverKeyValueRow(label: detail.rateLines[1].label, value: detail.rateLines[1].value)
                    }
                    if detail.rateLines.count > 2 {
                        UsagePopoverKeyValueRow(label: detail.rateLines[2].label, value: detail.rateLines[2].value)
                    }
                    if detail.rateLines.count > 3 {
                        UsagePopoverKeyValueRow(label: detail.rateLines[3].label, value: detail.rateLines[3].value)
                    }
                    if detail.rateLines.count > 4 {
                        UsagePopoverKeyValueRow(label: detail.rateLines[4].label, value: detail.rateLines[4].value)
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
    }
}

private struct UsagePopoverKeyValueRow: View {
    let label: String
    let value: String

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

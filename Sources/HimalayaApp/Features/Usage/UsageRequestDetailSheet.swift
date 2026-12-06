import Foundation
import HimalayaCore
import HimalayaDesign
import SwiftUI

/// Full-width in-page Request Detail view pushed directly inside the Usage workspace (zero modal popups).
/// Shares the sticky `44pt` `UsageDetailBreadcrumbBar` with `UsageSessionDetailPageView`, plus
/// `ConcentricCard` sections for KPI summary, 4-bucket token/cost anatomy, throughput/latency, and metadata.
internal struct UsageRequestDetailPageView: View {
    let viewModel: UsageViewModel?
    let record: UsageRequestRecord
    let returnTab: UsageViewTab
    let l10n: L10n
    let onCopyField: @MainActor (String, String) -> Void
    let onCopyJSON: @MainActor (UsageRequestRecord) -> Void
    let onPop: @MainActor () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme

    @State private var showScrollSeparator = false
    @State private var rowLayout: UsageCompactRowLayoutMachine = .unmeasured

    init(
        viewModel: UsageViewModel? = nil,
        record: UsageRequestRecord,
        returnTab: UsageViewTab,
        l10n: L10n,
        onCopyField: @escaping @MainActor (String, String) -> Void,
        onCopyJSON: @escaping @MainActor (UsageRequestRecord) -> Void,
        onPop: @escaping @MainActor () -> Void
    ) {
        self.viewModel = viewModel
        self.record = record
        self.returnTab = returnTab
        self.l10n = l10n
        self.onCopyField = onCopyField
        self.onCopyJSON = onCopyJSON
        self.onPop = onPop
    }

    var body: some View {
        let isDark = colorScheme == .dark
        let isCompact = rowLayout.isCompact
        let title = "\(record.effectiveDisplayModelID) · #\(record.turnKey.stepIndex)"
        let anatomy = UsageViewModel.requestCostAnatomySnapshot(for: record, l10n: l10n)
        let separatorBinding = $showScrollSeparator
        let isJSONCopyConfirmed = viewModel?.isCopyConfirmed(.copyRequestJSON) ?? false

        VStack(alignment: .leading, spacing: 0) {
            UsageDetailBreadcrumbBar(
                returnTab: returnTab,
                title: title,
                showBottomSeparator: showScrollSeparator,
                l10n: l10n,
                onPop: onPop
            ) {
                if isCompact {
                    HimalayaIconButton(
                        systemImage: "doc.on.doc",
                        helpText: l10n.usageDetailCopyJSON,
                        isConfirmed: isJSONCopyConfirmed
                    ) {
                        triggerCopyJSON()
                    }
                } else {
                    HimalayaSecondaryButton(
                        l10n.usageDetailCopyJSON,
                        systemImage: "doc.on.doc",
                        isConfirmed: isJSONCopyConfirmed
                    ) {
                        triggerCopyJSON()
                    }
                }
            }

            HimalayaScrollView(
                .vertical,
                indicators: .overlay,
                onScrollOffsetChange: { @MainActor @Sendable offset in
                    let shouldShow = offset <= HimalayaPageMetrics.scrollSeparatorThreshold
                    if separatorBinding.wrappedValue != shouldShow {
                        separatorBinding.wrappedValue = shouldShow
                    }
                }
            ) {
                VStack(alignment: .leading, spacing: 24) {
                    requestKPICard(isDark: isDark)

                    VStack(alignment: .leading, spacing: 0) {
                        HimalayaSectionHeader(l10n.usageRequestDetailCardAnatomy)
                        ConcentricCard {
                            UsageCostAnatomyBlockView(
                                anatomy: anatomy,
                                barHeight: 12,
                                showInlineTokens: true,
                                title: nil,
                                l10n: l10n,
                                isDark: isDark
                            )
                            .padding(.horizontal, 4)
                            .padding(.vertical, 4)
                        }
                    }

                    VStack(alignment: .leading, spacing: 0) {
                        HimalayaSectionHeader(l10n.usageDetailSectionPerformance)
                        ConcentricCard {
                            UsageRequestPerformanceRowsView(record: record, l10n: l10n, isDark: isDark, accent: theme.accent)
                        }
                    }

                    VStack(alignment: .leading, spacing: 0) {
                        HimalayaSectionHeader(l10n.usageDetailSectionBasic)
                        ConcentricCard {
                            UsageRequestBasicRowsView(record: record, l10n: l10n, isDark: isDark, onCopyField: onCopyField)
                        }
                    }

                    VStack(alignment: .leading, spacing: 0) {
                        HimalayaSectionHeader(l10n.usageDetailSectionCost)
                        ConcentricCard {
                            UsageRequestCostRowsView(record: record, l10n: l10n, isDark: isDark)
                        }
                    }
                }
                .padding(.horizontal, HimalayaPageMetrics.horizontalPadding)
                .padding(.top, 16)
                .padding(.bottom, HimalayaPageMetrics.bottomPadding)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(
            Color.clear
                .onGeometryChange(for: CGFloat.self) { proxy in
                    proxy.size.width
                } action: { width in
                    guard width > 0 else { return }
                    let next = UsageCompactRowLayoutMachine.next(from: rowLayout, width: Double(width))
                    if rowLayout != next {
                        rowLayout = next
                    }
                }
        )
        .onKeyPress(.escape) {
            guard HimalayaKeyboardSafety.canHandleCustomKeyEvent() else {
                return .ignored
            }
            onPop()
            return .handled
        }
    }

    private func requestKPICard(isDark: Bool) -> some View {
        let costText = record.isPriced ? UsageViewModel.formatDetailedCostUSD(record.costBreakdown.totalUSD) : "—"
        let tokensText = UsageViewModel.formatCCSwitchTokens(record.totalTokens)
        let cacheText = UsageViewModel.formatCacheHitRate(record.cacheHitRate)
        let speedText: String = if record.speedMeasurementKind != .unmeasured {
            UsageViewModel.formatPrimaryRequestSpeed(record, l10n: l10n)
        } else if let ms = record.totalDurationMs {
            UsageViewModel.formatExactSeconds(Double(ms))
        } else {
            "—"
        }
        // Only show total duration subtitle when the primary tile value is a speed (avoid duplicate "1.5s" / "1.5s").
        let durationSubtitle: String? = (record.speedMeasurementKind != .unmeasured)
            ? record.totalDurationMs.map { UsageViewModel.formatExactSeconds(Double($0)) }
            : nil
        let columns = [GridItem(.adaptive(minimum: 156), spacing: 12, alignment: .top)]
        let tileShape = RoundedRectangle(cornerRadius: HimalayaRadius.cardInner, style: .continuous)

        return ConcentricCard {
            LazyVGrid(columns: columns, alignment: .leading, spacing: 12) {
                kpiTile(
                    label: l10n.usageDetailTotalCost,
                    value: costText,
                    subtitle: record.costBreakdown.usedAboveThresholdRates ? ">200K" : nil,
                    isDark: isDark,
                    shape: tileShape
                )
                kpiTile(
                    label: l10n.usageDetailTotalTokens,
                    value: tokensText,
                    subtitle: "\(UsageViewModel.formatCompactTokens(record.totalPromptTokens)) in · \(UsageViewModel.formatCompactTokens(record.outputTokens)) out",
                    isDark: isDark,
                    shape: tileShape
                )
                kpiTile(
                    label: l10n.usageMetricCacheHit,
                    value: cacheText,
                    subtitle: nil,
                    isDark: isDark,
                    shape: tileShape
                )
                kpiTile(
                    label: l10n.usageRequestDetailKPISpeedDuration,
                    value: speedText,
                    subtitle: durationSubtitle,
                    isDark: isDark,
                    shape: tileShape
                )
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 4)
        }
    }

    private func kpiTile(
        label: String,
        value: String,
        subtitle: String?,
        isDark: Bool,
        shape: RoundedRectangle
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: label)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(HimalayaColor.textSecondary(isDark))
                .lineLimit(1)
            Text(verbatim: value)
                .font(.system(size: 16, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(
                    value == "—"
                        ? HimalayaColor.textTertiary(isDark)
                        : HimalayaColor.textPrimary(isDark)
                )
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .textSelection(.enabled)
            if let subtitle, !subtitle.isEmpty {
                Text(verbatim: subtitle)
                    .font(.system(size: 10.5, weight: .regular))
                    .monospacedDigit()
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, minHeight: 58, alignment: .topLeading)
        .background(HimalayaColor.inputSurface(isDark), in: shape)
    }

    private func triggerCopyJSON() {
        onCopyJSON(record)
        viewModel?.triggerCopyConfirmation(.copyRequestJSON)
    }
}

private struct UsageRequestBasicRowsView: View {
    let record: UsageRequestRecord
    let l10n: L10n
    let isDark: Bool
    let onCopyField: @MainActor (String, String) -> Void

    var body: some View {
        let sourceText = record.source == .sqliteProtobuf
            ? l10n.usageDetailSourceSQLite
            : l10n.usageDetailSourceJSONL
        let sourceColor = record.source == .sqliteProtobuf
            ? HimalayaColor.statusGreen(isDark)
            : HimalayaColor.textSecondary(isDark)
        let sessionStepText = "\(record.turnKey.conversationID) · #\(record.turnKey.stepIndex)"

        VStack(alignment: .leading, spacing: 0) {
            UsageDetailKVRow(
                label: l10n.usageDetailTimestamp,
                value: UsageViewModel.formatRequestFullTime(record.timestamp),
                monospaced: true,
                isDark: isDark
            )
            UsageDetailKVRow(
                label: l10n.usageDetailRawModelID,
                value: record.effectiveDisplayModelID,
                monospaced: true,
                copyHelpText: l10n.usageDetailCopyFieldHelp(l10n.usageDetailRawModelID),
                onCopy: {
                    onCopyField(record.effectiveDisplayModelID, l10n.usageRequestFieldCopied(l10n.usageDetailRawModelID))
                },
                isDark: isDark
            )
            UsageDetailKVRow(
                label: l10n.usageDetailConversationStep,
                value: sessionStepText,
                monospaced: true,
                copyHelpText: l10n.usageDetailCopyFieldHelp(l10n.usageDetailConversationStep),
                onCopy: {
                    onCopyField(record.turnKey.conversationID, l10n.usageRequestFieldCopied(l10n.usageDetailConversationStep))
                },
                isDark: isDark
            )
            if let responseID = record.responseID, !responseID.isEmpty {
                UsageDetailKVRow(
                    label: l10n.usageDetailResponseID,
                    value: responseID,
                    monospaced: true,
                    copyHelpText: l10n.usageDetailCopyFieldHelp(l10n.usageDetailResponseID),
                    onCopy: {
                        onCopyField(responseID, l10n.usageRequestFieldCopied(l10n.usageDetailResponseID))
                    },
                    isDark: isDark
                )
            }
            UsageDetailKVRow(
                label: l10n.usageDetailTelemetrySource,
                value: sourceText,
                valueColor: sourceColor,
                isDark: isDark
            )
        }
    }
}

private struct UsageRequestPerformanceRowsView: View {
    let record: UsageRequestRecord
    let l10n: L10n
    let isDark: Bool
    let accent: Color

    var body: some View {
        let hasE2EFallback = (record.speedMeasurementKind == .bufferedE2E)
        let decodeText: String = if let tps = record.decodeTokensPerSecond {
            UsageViewModel.formatSpeedWithUnit(tps)
        } else if let reason = record.speedExclusionReason {
            l10n.usageSpeedExclusionDetail(reason, hasE2EFallback: hasE2EFallback)
        } else {
            "—"
        }
        let decodeColor = record.decodeTokensPerSecond != nil
            ? accent
            : HimalayaColor.textTertiary(isDark)

        let e2eText: String = if let tps = record.e2eTokensPerSecond {
            UsageViewModel.formatSpeedWithUnit(tps)
        } else if let reason = record.estimatedSpeedExclusionReason {
            l10n.usageSpeedExclusionDetail(reason, hasE2EFallback: false)
        } else {
            "—"
        }
        let e2eColor: Color = if record.speedMeasurementKind == .bufferedE2E {
            accent
        } else if record.e2eTokensPerSecond != nil {
            HimalayaColor.textPrimary(isDark)
        } else {
            HimalayaColor.textTertiary(isDark)
        }

        let ttftText: String = if let ms = record.ttftMs {
            "\(UsageViewModel.formatExactSeconds(Double(ms))) (\(UsageViewModel.formatExactInteger(ms)) ms)"
        } else {
            "—"
        }
        let streamText: String = if let ms = record.streamingMs {
            "\(UsageViewModel.formatLatencyMs(Double(ms))) (\(UsageViewModel.formatExactInteger(ms)) ms)"
        } else {
            "—"
        }
        let totalText: String = if let ms = record.totalDurationMs {
            "\(UsageViewModel.formatExactSeconds(Double(ms))) (\(UsageViewModel.formatExactInteger(ms)) ms)"
        } else {
            "—"
        }

        VStack(alignment: .leading, spacing: 0) {
            UsageDetailKVRow(
                label: l10n.usageMethodologyDecodeTitle,
                value: decodeText,
                valueColor: decodeColor,
                isEmphasized: record.speedMeasurementKind == .exactDecode,
                isDark: isDark
            )
            UsageDetailKVRow(
                label: l10n.usageEstimatedSpeedLabel,
                value: e2eText,
                valueColor: e2eColor,
                isEmphasized: record.speedMeasurementKind == .bufferedE2E,
                isDark: isDark
            )
            UsageDetailKVRow(
                label: l10n.usageColFirstTokenShort,
                value: ttftText,
                isDark: isDark
            )
            UsageDetailKVRow(
                label: l10n.usageDetailStreamingDuration,
                value: streamText,
                isDark: isDark
            )
            UsageDetailKVRow(
                label: l10n.usageDetailTotalDuration,
                value: totalText,
                isEmphasized: true,
                showTopDivider: true,
                isDark: isDark
            )
        }
    }
}

private struct UsageRequestCostRowsView: View {
    let record: UsageRequestRecord
    let l10n: L10n
    let isDark: Bool

    var body: some View {
        let cost = record.costBreakdown
        let sourceText: String = if let tier = cost.provenance.sourceTier {
            l10n.usageSourceTierLabel(tier)
        } else {
            l10n.usageUnpricedShort
        }

        VStack(alignment: .leading, spacing: 0) {
            if record.isPriced {
                UsageDetailKVRow(
                    label: l10n.usageDetailSource,
                    value: sourceText,
                    valueColor: HimalayaColor.textSecondary(isDark),
                    isDark: isDark
                )
                UsageDetailKVRow(
                    label: l10n.usageDetailPricingTier,
                    value: cost.usedAboveThresholdRates ? l10n.usageDetailTierLongContext : l10n.usageDetailTierStandard,
                    valueColor: cost.usedAboveThresholdRates ? HimalayaColor.statusAmber(isDark) : HimalayaColor.textSecondary(isDark),
                    isDark: isDark
                )
                UsageDetailKVRow(
                    label: l10n.usageDetailFreshInput,
                    value: UsageViewModel.formatDetailedCostUSD(cost.inputUSD),
                    isDark: isDark
                )
                UsageDetailKVRow(
                    label: l10n.usageDetailOutput,
                    value: UsageViewModel.formatDetailedCostUSD(cost.outputUSD),
                    isDark: isDark
                )
                UsageDetailKVRow(
                    label: l10n.usageDetailCacheRead,
                    value: UsageViewModel.formatDetailedCostUSD(cost.cacheReadUSD),
                    isDark: isDark
                )
                if let cw5 = cost.cacheWrite5mUSD, cw5 > .zero {
                    UsageDetailKVRow(
                        label: l10n.usageDetailCacheWrite5m,
                        value: UsageViewModel.formatDetailedCostUSD(cw5),
                        isDark: isDark
                    )
                }
                if let cw1h = cost.cacheWrite1hUSD, cw1h > .zero {
                    UsageDetailKVRow(
                        label: l10n.usageDetailCacheWrite1h,
                        value: UsageViewModel.formatDetailedCostUSD(cw1h),
                        isDark: isDark
                    )
                }
                UsageDetailKVRow(
                    label: l10n.usageDetailTotalCost,
                    value: UsageViewModel.formatDetailedCostUSD(cost.totalUSD),
                    isEmphasized: true,
                    showTopDivider: true,
                    isDark: isDark
                )
            } else {
                UsageDetailKVRow(
                    label: l10n.usageDetailSource,
                    value: l10n.usageDetailUnpricedHint,
                    valueColor: HimalayaColor.statusAmber(isDark),
                    isDark: isDark
                )
            }
        }
    }
}

/// Legacy sheet wrapper retained for design-system contract compatibility; UsageModuleView routes strictly
/// through in-page `UsageRequestDetailPageView` with zero modal popups.
struct UsageRequestDetailSheet: View {
    let viewModel: UsageViewModel?
    let record: UsageRequestRecord
    let l10n: L10n
    let onCopyField: @MainActor (String, String) -> Void
    let onCopyJSON: @MainActor (UsageRequestRecord) -> Void
    let onClose: @MainActor () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme

    init(
        viewModel: UsageViewModel? = nil,
        record: UsageRequestRecord,
        l10n: L10n,
        onCopyField: @escaping @MainActor (String, String) -> Void,
        onCopyJSON: @escaping @MainActor (UsageRequestRecord) -> Void,
        onClose: @escaping @MainActor () -> Void
    ) {
        self.viewModel = viewModel
        self.record = record
        self.l10n = l10n
        self.onCopyField = onCopyField
        self.onCopyJSON = onCopyJSON
        self.onClose = onClose
    }

    var body: some View {
        let isDark = colorScheme == .dark
        let title = "\(record.effectiveDisplayModelID) · #\(record.turnKey.stepIndex)"
        let isJSONCopyConfirmed = viewModel?.isCopyConfirmed(.copyRequestJSON) ?? false

        HimalayaSheetChrome(
            title: title,
            systemImage: "chart.bar.doc.horizontal",
            iconTone: .accent,
            size: .standard,
            cancelTitle: l10n.close,
            closeHelpText: l10n.close,
            onClose: onClose
        ) {
            HimalayaSecondaryButton(
                l10n.usageDetailCopyJSON,
                systemImage: "doc.on.doc",
                isConfirmed: isJSONCopyConfirmed
            ) {
                triggerCopyJSON()
            }
        } primaryFooter: {
            EmptyView()
        } content: {
            basicInfoSection(isDark: isDark)
            performanceSection(isDark: isDark)
            tokensSection(isDark: isDark)
            costSection(isDark: isDark)
        }
    }

    private func triggerCopyJSON() {
        onCopyJSON(record)
        viewModel?.triggerCopyConfirmation(.copyRequestJSON)
    }

    // MARK: - Sections

    private func basicInfoSection(isDark: Bool) -> some View {
        let sourceText = record.source == .sqliteProtobuf
            ? l10n.usageDetailSourceSQLite
            : l10n.usageDetailSourceJSONL
        let sourceColor = record.source == .sqliteProtobuf
            ? HimalayaColor.statusGreen(isDark)
            : HimalayaColor.textSecondary(isDark)
        let sessionStepText = "\(record.turnKey.conversationID) · #\(record.turnKey.stepIndex)"

        return UsageDetailSectionBox(title: l10n.usageDetailSectionBasic, isDark: isDark) {
            UsageDetailKVRow(
                label: l10n.usageDetailTimestamp,
                value: UsageViewModel.formatRequestFullTime(record.timestamp),
                monospaced: true,
                isDark: isDark
            )
            UsageDetailKVRow(
                label: l10n.usageDetailRawModelID,
                value: record.effectiveDisplayModelID,
                monospaced: true,
                copyHelpText: l10n.usageDetailCopyFieldHelp(l10n.usageDetailRawModelID),
                onCopy: {
                    onCopyField(record.effectiveDisplayModelID, l10n.usageRequestFieldCopied(l10n.usageDetailRawModelID))
                },
                isDark: isDark
            )
            UsageDetailKVRow(
                label: l10n.usageDetailConversationStep,
                value: sessionStepText,
                monospaced: true,
                copyHelpText: l10n.usageDetailCopyFieldHelp(l10n.usageDetailConversationStep),
                onCopy: {
                    onCopyField(record.turnKey.conversationID, l10n.usageRequestFieldCopied(l10n.usageDetailConversationStep))
                },
                isDark: isDark
            )
            if let responseID = record.responseID, !responseID.isEmpty {
                UsageDetailKVRow(
                    label: l10n.usageDetailResponseID,
                    value: responseID,
                    monospaced: true,
                    copyHelpText: l10n.usageDetailCopyFieldHelp(l10n.usageDetailResponseID),
                    onCopy: {
                        onCopyField(responseID, l10n.usageRequestFieldCopied(l10n.usageDetailResponseID))
                    },
                    isDark: isDark
                )
            }
            UsageDetailKVRow(
                label: l10n.usageDetailTelemetrySource,
                value: sourceText,
                valueColor: sourceColor,
                isDark: isDark
            )
        }
    }

    private func performanceSection(isDark: Bool) -> some View {
        UsageDetailSectionBox(title: l10n.usageDetailSectionPerformance, isDark: isDark) {
            UsageRequestPerformanceRowsView(
                record: record,
                l10n: l10n,
                isDark: isDark,
                accent: theme.accent
            )
        }
    }

    private func tokensSection(isDark: Bool) -> some View {
        let cacheTone = UsageCacheTone.classify(record.cacheHitRate)
        let cacheColor: Color = switch cacheTone {
        case .warm: HimalayaColor.statusGreen(isDark)
        case .partial: HimalayaColor.statusAmber(isDark)
        case .cold: HimalayaColor.statusRed(isDark)
        case .unavailable: HimalayaColor.textTertiary(isDark)
        }

        return UsageDetailSectionBox(title: l10n.usageDetailSectionTokens, isDark: isDark) {
            UsageDetailKVRow(
                label: l10n.usageDetailFreshInput,
                value: UsageViewModel.formatExactInteger(record.inputTokens),
                isDark: isDark
            )
            UsageDetailKVRow(
                label: l10n.usageDetailOutput,
                value: UsageViewModel.formatExactInteger(record.outputTokens),
                isDark: isDark
            )
            if let thinking = record.thinkingTokens, thinking > 0 {
                UsageDetailKVRow(
                    label: l10n.usageDetailThinking,
                    value: UsageViewModel.formatExactInteger(thinking),
                    valueColor: HimalayaColor.textSecondary(isDark),
                    isDark: isDark
                )
            }
            UsageDetailKVRow(
                label: l10n.usageDetailCacheRead,
                value: UsageViewModel.formatExactInteger(record.cacheReadTokens),
                isDark: isDark
            )
            if record.cacheWrite5mTokens > 0 {
                UsageDetailKVRow(
                    label: l10n.usageDetailCacheWrite5m,
                    value: UsageViewModel.formatExactInteger(record.cacheWrite5mTokens),
                    isDark: isDark
                )
            }
            if record.cacheWrite1hTokens > 0 {
                UsageDetailKVRow(
                    label: l10n.usageDetailCacheWrite1h,
                    value: UsageViewModel.formatExactInteger(record.cacheWrite1hTokens),
                    isDark: isDark
                )
            }
            UsageDetailKVRow(
                label: l10n.usageMetricCacheHit,
                value: UsageViewModel.formatCacheHitRate(record.cacheHitRate),
                valueColor: cacheColor,
                isEmphasized: true,
                isDark: isDark
            )
            UsageDetailKVRow(
                label: l10n.usageDetailTotalTokens,
                value: UsageViewModel.formatExactInteger(record.totalTokens),
                isEmphasized: true,
                showTopDivider: true,
                isDark: isDark
            )
        }
    }

    private func costSection(isDark: Bool) -> some View {
        let cost = record.costBreakdown
        let sourceText: String = if let tier = cost.provenance.sourceTier {
            l10n.usageSourceTierLabel(tier)
        } else {
            l10n.usageUnpricedShort
        }

        return UsageDetailSectionBox(title: l10n.usageDetailSectionCost, isDark: isDark) {
            if record.isPriced {
                UsageDetailKVRow(
                    label: l10n.usageDetailSource,
                    value: sourceText,
                    valueColor: HimalayaColor.textSecondary(isDark),
                    isDark: isDark
                )
                UsageDetailKVRow(
                    label: l10n.usageDetailPricingTier,
                    value: cost.usedAboveThresholdRates ? l10n.usageDetailTierLongContext : l10n.usageDetailTierStandard,
                    valueColor: cost.usedAboveThresholdRates ? HimalayaColor.statusAmber(isDark) : HimalayaColor.textSecondary(isDark),
                    isDark: isDark
                )
                UsageDetailKVRow(
                    label: l10n.usageDetailFreshInput,
                    value: UsageViewModel.formatDetailedCostUSD(cost.inputUSD),
                    isDark: isDark
                )
                UsageDetailKVRow(
                    label: l10n.usageDetailOutput,
                    value: UsageViewModel.formatDetailedCostUSD(cost.outputUSD),
                    isDark: isDark
                )
                UsageDetailKVRow(
                    label: l10n.usageDetailCacheRead,
                    value: UsageViewModel.formatDetailedCostUSD(cost.cacheReadUSD),
                    isDark: isDark
                )
                if let cw5 = cost.cacheWrite5mUSD, cw5 > .zero {
                    UsageDetailKVRow(
                        label: l10n.usageDetailCacheWrite5m,
                        value: UsageViewModel.formatDetailedCostUSD(cw5),
                        isDark: isDark
                    )
                }
                if let cw1h = cost.cacheWrite1hUSD, cw1h > .zero {
                    UsageDetailKVRow(
                        label: l10n.usageDetailCacheWrite1h,
                        value: UsageViewModel.formatDetailedCostUSD(cw1h),
                        isDark: isDark
                    )
                }
                UsageDetailKVRow(
                    label: l10n.usageDetailTotalCost,
                    value: UsageViewModel.formatDetailedCostUSD(cost.totalUSD),
                    isEmphasized: true,
                    showTopDivider: true,
                    isDark: isDark
                )
            } else {
                UsageDetailKVRow(
                    label: l10n.usageDetailSource,
                    value: l10n.usageDetailUnpricedHint,
                    valueColor: HimalayaColor.statusAmber(isDark),
                    isDark: isDark
                )
            }
        }
    }
}

// MARK: - Detail Section & Key-Value Row

private struct UsageDetailSectionBox<Content: View>: View {
    let title: String
    let isDark: Bool
    private let content: Content

    init(title: String, isDark: Bool, @ViewBuilder content: () -> Content) {
        self.title = title
        self.isDark = isDark
        self.content = content()
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(HimalayaColor.textSecondary(isDark))
                .padding(.horizontal, 4)

            VStack(alignment: .leading, spacing: 0) {
                content
            }
            .padding(.vertical, 4)
            .background(HimalayaColor.cardSurface(isDark), in: shape)
            .overlay(
                shape.strokeBorder(HimalayaColor.borderSubtle(isDark), lineWidth: 1)
            )
        }
    }
}

private struct UsageDetailKVRow: View {
    let label: String
    let value: String
    var valueColor: Color? = nil
    var monospaced: Bool = false
    var isEmphasized: Bool = false
    var showTopDivider: Bool = false
    var copyHelpText: String? = nil
    var onCopy: (@MainActor () -> Void)? = nil
    let isDark: Bool

    var body: some View {
        VStack(spacing: 0) {
            if showTopDivider {
                Rectangle()
                    .fill(HimalayaColor.borderSubtle(isDark))
                    .frame(height: 1)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 4)
            }

            HStack(spacing: 8) {
                Text(label)
                    .font(.system(size: 12, weight: .regular))
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
                    .lineLimit(1)

                Spacer(minLength: 8)

                Text(verbatim: value)
                    .font(
                        monospaced
                            ? .system(size: 11.5, weight: isEmphasized ? .semibold : .medium, design: .monospaced)
                            : .system(size: 12, weight: isEmphasized ? .semibold : .medium)
                    )
                    .monospacedDigit()
                    .foregroundStyle(valueColor ?? HimalayaColor.textPrimary(isDark))
                    .lineLimit(2)
                    .multilineTextAlignment(.trailing)
                    .truncationMode(.middle)
                    .textSelection(.enabled)

                if let onCopy, let copyHelpText {
                    HimalayaIconButton(
                        systemImage: "doc.on.doc",
                        helpText: copyHelpText,
                        action: onCopy
                    )
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, onCopy != nil ? 0 : 6)
            .frame(minHeight: 30)
        }
    }
}

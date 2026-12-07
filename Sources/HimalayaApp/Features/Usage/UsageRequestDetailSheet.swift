import Foundation
import HimalayaCore
import HimalayaDesign
import SwiftUI

private enum UsageDetailScrollSeparatorPhase: Equatable {
    case hidden, visible
    var isVisible: Bool { self == .visible }
}

/// Full-width in-page Request Detail view pushed directly inside the Usage workspace (zero modal popups).
/// Shares `UsageDetailBreadcrumbBar` with `UsageSessionDetailPageView`, plus 5 `ConcentricCard` sections:
/// KPI summary, 4-bucket cost anatomy, throughput/latency, basic metadata, and cost breakdown.
internal struct UsageRequestDetailPageView: View {
    var viewModel: UsageViewModel? = nil
    let record: UsageRequestRecord
    let returnTab: UsageViewTab
    let l10n: L10n
    let onCopyField: @MainActor (String, String) -> Void
    let onCopyJSON: @MainActor (UsageRequestRecord) -> Void
    let onPop: @MainActor () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme
    @State private var scrollSeparator: UsageDetailScrollSeparatorPhase = .hidden
    @State private var rowLayout: UsageCompactRowLayoutMachine = .unmeasured

    var body: some View {
        let isDark = colorScheme == .dark
        let title = "\(record.effectiveDisplayModelID) · #\(record.turnKey.stepIndex)"
        let anatomy = UsageViewModel.requestCostAnatomySnapshot(for: record, l10n: l10n)
        let separatorBinding = $scrollSeparator
        let isJSONCopyConfirmed = viewModel?.isCopyConfirmed(.copyRequestJSON) ?? false

        VStack(alignment: .leading, spacing: 0) {
            UsageDetailBreadcrumbBar(
                returnTab: returnTab, title: title, showBottomSeparator: scrollSeparator.isVisible, l10n: l10n, onPop: onPop
            ) {
                if rowLayout.isCompact {
                    HimalayaIconButton(systemImage: "doc.on.doc", helpText: l10n.usageDetailCopyJSON, isConfirmed: isJSONCopyConfirmed) { triggerCopyJSON() }
                } else {
                    HimalayaSecondaryButton(l10n.usageDetailCopyJSON, systemImage: "doc.on.doc", isConfirmed: isJSONCopyConfirmed) { triggerCopyJSON() }
                }
            }

            HimalayaScrollView(
                .vertical, indicators: .overlay,
                onScrollOffsetChange: { @MainActor @Sendable offset in
                    let next: UsageDetailScrollSeparatorPhase = offset <= HimalayaPageMetrics.scrollSeparatorThreshold ? .visible : .hidden
                    if separatorBinding.wrappedValue != next { separatorBinding.wrappedValue = next }
                }
            ) {
                VStack(alignment: .leading, spacing: 24) {
                    requestKPICard(isDark: isDark)
                    detailCard(l10n.usageRequestDetailCardAnatomy) {
                        UsageCostAnatomyBlockView(anatomy: anatomy, barHeight: 12, showInlineTokens: true, title: nil, l10n: l10n, isDark: isDark)
                            .padding(4)
                    }
                    detailCard(l10n.usageDetailSectionPerformance) {
                        UsageRequestPerformanceRowsView(record: record, l10n: l10n, isDark: isDark, accent: theme.accent)
                    }
                    detailCard(l10n.usageDetailSectionBasic) {
                        UsageRequestBasicRowsView(record: record, l10n: l10n, isDark: isDark, onCopyField: onCopyField)
                    }
                    detailCard(l10n.usageDetailSectionCost) {
                        UsageRequestCostRowsView(record: record, l10n: l10n, isDark: isDark)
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
        .usageObserveWidth { width in
            let next = UsageCompactRowLayoutMachine.next(from: rowLayout, width: Double(width))
            if rowLayout != next { rowLayout = next }
        }
        .onKeyPress(.escape) {
            guard HimalayaKeyboardSafety.canHandleCustomKeyEvent() else { return .ignored }
            onPop(); return .handled
        }
    }

    private func detailCard<Content: View>(_ header: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HimalayaSectionHeader(header)
            ConcentricCard { content() }
        }
    }

    private func requestKPICard(isDark: Bool) -> some View {
        let costText = record.isPriced ? UsageViewModel.formatDetailedCostUSD(record.costBreakdown.totalUSD) : "—"
        let speedText: String = if record.speedMeasurementKind != .unmeasured {
            UsageViewModel.formatPrimaryRequestSpeed(record, l10n: l10n)
        } else if let ms = record.totalDurationMs {
            UsageViewModel.formatExactSeconds(Double(ms))
        } else { "—" }
        let durationSubtitle: String? = (record.speedMeasurementKind != .unmeasured)
            ? record.totalDurationMs.map { UsageViewModel.formatExactSeconds(Double($0)) } : nil
        let columns = [GridItem(.adaptive(minimum: 156), spacing: 12, alignment: .top)]

        return ConcentricCard {
            LazyVGrid(columns: columns, alignment: .leading, spacing: 12) {
                UsageDetailKPITile(
                    label: l10n.usageDetailTotalCost, value: costText,
                    subtitle: record.costBreakdown.usedAboveThresholdRates ? ">200K" : nil, isDark: isDark
                )
                UsageDetailKPITile(
                    label: l10n.usageDetailTotalTokens, value: UsageViewModel.formatCCSwitchTokens(record.totalTokens),
                    subtitle: "\(UsageViewModel.formatCompactTokens(record.totalPromptTokens)) in · \(UsageViewModel.formatCompactTokens(record.outputTokens)) out",
                    isDark: isDark
                )
                UsageDetailKPITile(label: l10n.usageMetricCacheHit, value: UsageViewModel.formatCacheHitRate(record.cacheHitRate), isDark: isDark)
                UsageDetailKPITile(label: l10n.usageRequestDetailKPISpeedDuration, value: speedText, subtitle: durationSubtitle, isDark: isDark)
            }
            .padding(4)
        }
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
        let isSQLite = record.source == .sqliteProtobuf
        VStack(alignment: .leading, spacing: 0) {
            UsageDetailKVRow(label: l10n.usageDetailTimestamp, value: UsageViewModel.formatRequestFullTime(record.timestamp), monospaced: true, isDark: isDark)
            copyableRow(label: l10n.usageDetailRawModelID, display: record.effectiveDisplayModelID, copyValue: record.effectiveDisplayModelID)
            copyableRow(label: l10n.usageDetailConversationStep, display: "\(record.turnKey.conversationID) · #\(record.turnKey.stepIndex)", copyValue: record.turnKey.conversationID)
            if let responseID = record.responseID, !responseID.isEmpty {
                copyableRow(label: l10n.usageDetailResponseID, display: responseID, copyValue: responseID)
            }
            UsageDetailKVRow(
                label: l10n.usageDetailTelemetrySource,
                value: isSQLite ? l10n.usageDetailSourceSQLite : l10n.usageDetailSourceJSONL,
                valueColor: isSQLite ? HimalayaColor.statusGreen(isDark) : HimalayaColor.textSecondary(isDark),
                isDark: isDark
            )
        }
    }

    private func copyableRow(label: String, display: String, copyValue: String) -> some View {
        UsageDetailKVRow(
            label: label, value: display, monospaced: true,
            copyHelpText: l10n.usageDetailCopyFieldHelp(label),
            onCopy: { onCopyField(copyValue, l10n.usageRequestFieldCopied(label)) },
            isDark: isDark
        )
    }
}

private struct UsageRequestPerformanceRowsView: View {
    let record: UsageRequestRecord
    let l10n: L10n
    let isDark: Bool
    let accent: Color

    var body: some View {
        let hasE2E = record.speedMeasurementKind == .bufferedE2E
        let decodeText = record.decodeTokensPerSecond.map(UsageViewModel.formatSpeedWithUnit)
            ?? record.speedExclusionReason.map { l10n.usageSpeedExclusionDetail($0, hasE2EFallback: hasE2E) } ?? "—"
        let e2eText = record.e2eTokensPerSecond.map(UsageViewModel.formatSpeedWithUnit)
            ?? record.estimatedSpeedExclusionReason.map { l10n.usageSpeedExclusionDetail($0, hasE2EFallback: false) } ?? "—"
        let e2eColor: Color = hasE2E ? accent : (record.e2eTokensPerSecond != nil ? HimalayaColor.textPrimary(isDark) : HimalayaColor.textTertiary(isDark))

        VStack(alignment: .leading, spacing: 0) {
            UsageDetailKVRow(
                label: l10n.usageMethodologyDecodeTitle, value: decodeText,
                valueColor: record.decodeTokensPerSecond != nil ? accent : HimalayaColor.textTertiary(isDark),
                isEmphasized: record.speedMeasurementKind == .exactDecode, isDark: isDark
            )
            UsageDetailKVRow(label: l10n.usageEstimatedSpeedLabel, value: e2eText, valueColor: e2eColor, isEmphasized: hasE2E, isDark: isDark)
            UsageDetailKVRow(label: l10n.usageColFirstTokenShort, value: fmtMs(record.ttftMs, useLatency: false), isDark: isDark)
            UsageDetailKVRow(label: l10n.usageDetailStreamingDuration, value: fmtMs(record.streamingMs, useLatency: true), isDark: isDark)
            UsageDetailKVRow(label: l10n.usageDetailTotalDuration, value: fmtMs(record.totalDurationMs, useLatency: false), isEmphasized: true, showTopDivider: true, isDark: isDark)
        }
    }

    private func fmtMs(_ ms: Int64?, useLatency: Bool) -> String {
        guard let ms else { return "—" }
        let primary = useLatency ? UsageViewModel.formatLatencyMs(Double(ms)) : UsageViewModel.formatExactSeconds(Double(ms))
        return "\(primary) (\(UsageViewModel.formatExactInteger(ms)) ms)"
    }
}

private struct UsageRequestCostRowsView: View {
    let record: UsageRequestRecord
    let l10n: L10n
    let isDark: Bool

    var body: some View {
        let cost = record.costBreakdown
        let sourceText = cost.provenance.sourceTier.map { l10n.usageSourceTierLabel($0) } ?? l10n.usageUnpricedShort

        VStack(alignment: .leading, spacing: 0) {
            if record.isPriced {
                UsageDetailKVRow(label: l10n.usageDetailSource, value: sourceText, valueColor: HimalayaColor.textSecondary(isDark), isDark: isDark)
                UsageDetailKVRow(
                    label: l10n.usageDetailPricingTier,
                    value: cost.usedAboveThresholdRates ? l10n.usageDetailTierLongContext : l10n.usageDetailTierStandard,
                    valueColor: cost.usedAboveThresholdRates ? HimalayaColor.statusAmber(isDark) : HimalayaColor.textSecondary(isDark),
                    isDark: isDark
                )
                UsageDetailKVRow(label: l10n.usageDetailFreshInput, value: UsageViewModel.formatDetailedCostUSD(cost.inputUSD), isDark: isDark)
                UsageDetailKVRow(label: l10n.usageDetailOutput, value: UsageViewModel.formatDetailedCostUSD(cost.outputUSD), isDark: isDark)
                UsageDetailKVRow(label: l10n.usageDetailCacheRead, value: UsageViewModel.formatDetailedCostUSD(cost.cacheReadUSD), isDark: isDark)
                if let cw5 = cost.cacheWrite5mUSD, cw5 > .zero {
                    UsageDetailKVRow(label: l10n.usageDetailCacheWrite5m, value: UsageViewModel.formatDetailedCostUSD(cw5), isDark: isDark)
                }
                if let cw1h = cost.cacheWrite1hUSD, cw1h > .zero {
                    UsageDetailKVRow(label: l10n.usageDetailCacheWrite1h, value: UsageViewModel.formatDetailedCostUSD(cw1h), isDark: isDark)
                }
                UsageDetailKVRow(label: l10n.usageDetailTotalCost, value: UsageViewModel.formatDetailedCostUSD(cost.totalUSD), isEmphasized: true, showTopDivider: true, isDark: isDark)
            } else {
                UsageDetailKVRow(label: l10n.usageDetailSource, value: l10n.usageDetailUnpricedHint, valueColor: HimalayaColor.statusAmber(isDark), isDark: isDark)
            }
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
                Rectangle().fill(HimalayaColor.borderSubtle(isDark)).frame(height: 1)
                    .padding(.horizontal, 12).padding(.vertical, 4)
            }
            HStack(spacing: 8) {
                Text(label).font(.system(size: 12)).foregroundStyle(HimalayaColor.textSecondary(isDark)).lineLimit(1)
                Spacer(minLength: 8)
                Text(verbatim: value)
                    .font(monospaced
                        ? .system(size: 11.5, weight: isEmphasized ? .semibold : .medium, design: .monospaced)
                        : .system(size: 12, weight: isEmphasized ? .semibold : .medium))
                    .monospacedDigit()
                    .foregroundStyle(valueColor ?? HimalayaColor.textPrimary(isDark))
                    .lineLimit(2).multilineTextAlignment(.trailing).truncationMode(.middle).textSelection(.enabled)
                if let onCopy, let copyHelpText {
                    HimalayaIconButton(systemImage: "doc.on.doc", helpText: copyHelpText, action: onCopy)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, onCopy != nil ? 0 : 6)
            .frame(minHeight: 30)
        }
    }
}

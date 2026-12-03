import Foundation
import HimalayaCore
import HimalayaDesign
import SwiftUI

/// Unified macOS Sheet inspecting a single Antigravity request turn (basic metadata, throughput, tokens, cost).
/// Built strictly on `HimalayaSheetChrome(.standard)` (`520pt`, `Esc` dismiss, `HimalayaScrollView`, `.textSelection(.enabled)`).
struct UsageRequestDetailSheet: View {
    let record: UsageRequestRecord
    let l10n: L10n
    let onCopyField: @MainActor (String, String) -> Void
    let onCopyJSON: @MainActor (UsageRequestRecord) -> Void
    let onClose: @MainActor () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme
    @State private var copyConfirmState: SheetCopyConfirmState = .idle
    @State private var copyConfirmTask: Task<Void, Never>?

    private enum SheetCopyConfirmState: Equatable {
        case idle
        case confirmed(generation: UInt64)
    }

    @State private var copyGeneration: UInt64 = 0

    var body: some View {
        let isDark = colorScheme == .dark
        let title = "\(record.effectiveDisplayModelID) · #\(record.turnKey.stepIndex)"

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
        .onDisappear {
            copyConfirmTask?.cancel()
            copyConfirmTask = nil
        }
    }

    private var isJSONCopyConfirmed: Bool {
        if case .confirmed = copyConfirmState { return true }
        return false
    }

    private func triggerCopyJSON() {
        onCopyJSON(record)
        copyConfirmTask?.cancel()
        copyGeneration &+= 1
        let gen = copyGeneration
        copyConfirmState = .confirmed(generation: gen)
        copyConfirmTask = Task { @MainActor in
            do {
                try await Task.sleep(for: .milliseconds(1_200))
            } catch {
                return
            }
            if case .confirmed(let active) = copyConfirmState, active == gen {
                copyConfirmState = .idle
            }
        }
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
        let estimatedText: String = if let tps = record.estimatedTokensPerSecond {
            UsageViewModel.formatCCSwitchEstimatedSpeed(tps)
        } else if let reason = record.estimatedSpeedExclusionReason {
            l10n.usageSpeedExclusionDetail(reason)
        } else {
            "—"
        }
        let estimatedColor = record.estimatedTokensPerSecond != nil
            ? theme.accent
            : HimalayaColor.textTertiary(isDark)

        let decodeText: String = if let tps = record.decodeTokensPerSecond {
            UsageViewModel.formatSpeedWithUnit(tps)
        } else if let reason = record.speedExclusionReason {
            l10n.usageSpeedExclusionDetail(reason)
        } else {
            "—"
        }

        let ttftText: String = if let ms = record.ttftMs {
            "\(UsageViewModel.formatCCSwitchSeconds(Double(ms))) (\(UsageViewModel.formatExactInteger(ms)) ms)"
        } else {
            "—"
        }
        let streamText: String = if let ms = record.streamingMs {
            "\(UsageViewModel.formatLatencyMs(Double(ms))) (\(UsageViewModel.formatExactInteger(ms)) ms)"
        } else {
            "—"
        }
        let totalText: String = if let ms = record.totalDurationMs {
            "\(UsageViewModel.formatCCSwitchSeconds(Double(ms))) (\(UsageViewModel.formatExactInteger(ms)) ms)"
        } else {
            "—"
        }

        return UsageDetailSectionBox(title: l10n.usageDetailSectionPerformance, isDark: isDark) {
            UsageDetailKVRow(
                label: l10n.usageEstimatedSpeedLabel,
                value: estimatedText,
                valueColor: estimatedColor,
                isEmphasized: true,
                isDark: isDark
            )
            UsageDetailKVRow(
                label: l10n.usageMethodologyDecodeTitle,
                value: decodeText,
                valueColor: record.decodeTokensPerSecond != nil ? HimalayaColor.textPrimary(isDark) : HimalayaColor.textTertiary(isDark),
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

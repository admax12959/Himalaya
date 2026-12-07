import Foundation
import HimalayaCore
import HimalayaDesign
import SwiftUI

private enum UsageHabitMetricTone: Equatable, Sendable {
    case positive, warning, error, quiet, muted

    func color(isDark: Bool, forDot: Bool = false) -> Color {
        switch self {
        case .positive: HimalayaColor.statusGreen(isDark)
        case .warning: HimalayaColor.statusAmber(isDark)
        case .error: HimalayaColor.statusRed(isDark)
        case .quiet: forDot ? HimalayaColor.borderControl(isDark) : HimalayaColor.textPrimary(isDark)
        case .muted: forDot ? HimalayaColor.borderControl(isDark) : HimalayaColor.textTertiary(isDark)
        }
    }
}

// MARK: - Borderless Editorial Hero + 4-Bucket Spectrum + 4-Habit Swiss Rail

internal struct UsageOverviewHeroSection: View {
    let viewModel: UsageViewModel
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var topRowLayout: UsageFinOpsLedgerLayoutMachine = .unmeasured
    @State private var habitRailLayout: UsageCostAnatomyLegendLayoutMachine = .unmeasured

    private var activeRangeDisplayLabel: String {
        switch viewModel.timeWindowSelection {
        case .preset(let preset): return l10n.usageRangePresetLabel(preset)
        case .custom(let range):
            let s = range.startDay.count >= 10 ? String(range.startDay.dropFirst(5)) : range.startDay
            let e = range.endDay.count >= 10 ? String(range.endDay.dropFirst(5)) : range.endDay
            return range.startDay == range.endDay ? s : "\(s) – \(e)"
        }
    }

    private func focusedEyebrowLabel(for focus: UsageTrendBucketFocus) -> String {
        let id = focus.bucketID
        guard focus.isHourly, id.count >= 13, let tIdx = id.firstIndex(of: "T") else { return id }
        let hour = Int(id[id.index(after: tIdx)...]) ?? 0
        let next = (hour + 1) % 24
        let span = "\(hour >= 10 ? "\(hour)" : "0\(hour)"):00–\(next >= 10 ? "\(next)" : "0\(next)"):00"
        if let custom = viewModel.customDateRange, custom.dayCount > 1 {
            let day = String(id[..<tIdx])
            return "\(day.count >= 10 ? String(day.dropFirst(5)) : day) \(span)"
        }
        return span
    }

    private func cacheHitColor(for rate: Double?, isDark: Bool) -> Color {
        switch UsageCacheTone.classify(rate) {
        case .warm: HimalayaColor.statusGreen(isDark)
        case .partial: HimalayaColor.statusAmber(isDark)
        case .cold: HimalayaColor.statusRed(isDark)
        case .unavailable: HimalayaColor.textTertiary(isDark)
        }
    }

    var body: some View {
        let isDark = colorScheme == .dark
        let windowMetrics = viewModel.heroMetrics
        if windowMetrics.totalRequests == 0 && viewModel.focusedBucket == nil {
            emptyWindowHero(isDark: isDark)
        } else {
            populatedHero(isDark: isDark, windowMetrics: windowMetrics)
        }
    }

    private func emptyWindowHero(isDark: Bool) -> some View {
        VStack(spacing: 14) {
            Text(l10n.usageEmptyWindowForSelection(activeRangeDisplayLabel))
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(HimalayaColor.textSecondary(isDark))
                .multilineTextAlignment(.center)
            HStack(spacing: 10) {
                if viewModel.selectedPresetSelection != .all {
                    HimalayaPrimaryButton(l10n.usageRangePresetLabel(.all)) { viewModel.selectPresetRange(.all) }
                }
                HimalayaSecondaryButton(l10n.usageScanAction, systemImage: "arrow.clockwise", isLoading: viewModel.isScanning) {
                    viewModel.manualRescan()
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 48)
    }

    private func populatedHero(isDark: Bool, windowMetrics: UsageHeroMetricSnapshot) -> some View {
        let focus = viewModel.focusedBucket
        let isFocused = focus != nil
        let metrics = viewModel.focusedHeroMetrics
        let eyebrow = focus.map(focusedEyebrowLabel(for:)) ?? activeRangeDisplayLabel
        let isAllUnpriced = metrics.pricingCoverage == .completelyUnpriced
        let isPartiallyPriced: Bool = if case .partiallyPriced = metrics.pricingCoverage { true } else { false }
        let costText = (isAllUnpriced || !metrics.hasPricedData) ? "—" : UsageViewModel.formatCostUSD(metrics.totalCostUSD)
        var noteParts: [String] = []
        if isFocused { noteParts.append(l10n.usageHeroWindowAggregateNote) }
        if viewModel.isPartiallyPriced { noteParts.append(l10n.usageHeroPricedSubsetOnlyNote(viewModel.pricedRequestCount)) }
        let spectrumNote = noteParts.isEmpty ? nil : noteParts.joined(separator: " · ")

        let primaryBlock = primaryCostBlock(
            eyebrow: eyebrow, costText: costText, isAllUnpriced: isAllUnpriced,
            isPartiallyPriced: isPartiallyPriced, isFocused: isFocused, metrics: metrics, isDark: isDark
        )
        let scalarsStrip = secondaryScalarsStrip(metrics: metrics, isDark: isDark)

        return VStack(alignment: .leading, spacing: 24) {
            if topRowLayout.isStacked { VStack(alignment: .leading, spacing: 18) { primaryBlock; scalarsStrip } }
            else { HStack(alignment: .bottom, spacing: 24) { primaryBlock; Spacer(minLength: 16); scalarsStrip } }

            let anatomy = viewModel.overviewCostAnatomySnapshot(l10n: l10n)
            if !anatomy.buckets.isEmpty {
                UsageCostSpectrumInlineView(anatomy: anatomy, contextNote: spectrumNote, l10n: l10n, isDark: isDark)
            }
            VStack(alignment: .leading, spacing: 0) {
                Rectangle().fill(HimalayaColor.borderSubtle(isDark)).frame(height: 1).padding(.bottom, 18)
                fourHabitSwissRail(windowMetrics: windowMetrics, isDark: isDark)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .usageObserveWidth { width in
            let nextTop = UsageFinOpsLedgerLayoutMachine.next(from: topRowLayout, width: Double(width))
            if topRowLayout != nextTop { topRowLayout = nextTop }
            let nextRail = UsageCostAnatomyLegendLayoutMachine.next(from: habitRailLayout, width: Double(width))
            if habitRailLayout != nextRail { habitRailLayout = nextRail }
        }
    }

    private func primaryCostBlock(
        eyebrow: String, costText: String, isAllUnpriced: Bool, isPartiallyPriced: Bool,
        isFocused: Bool, metrics: UsageHeroMetricSnapshot, isDark: Bool
    ) -> some View {
        let amber = HimalayaColor.statusAmber(isDark)
        let finOps = viewModel.heroMetrics.finOps

        return VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: eyebrow).font(.system(size: 11.5, weight: .medium)).monospacedDigit()
                .foregroundStyle(isFocused ? theme.accent : HimalayaColor.textTertiary(isDark)).lineLimit(1)

            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(verbatim: costText)
                    .font(.system(size: 40, weight: .semibold)).tracking(-1.2).monospacedDigit()
                    .contentTransition(reduceMotion ? .identity : .numericText())
                    .foregroundStyle(isAllUnpriced ? amber : (metrics.hasPricedData ? HimalayaColor.textPrimary(isDark) : HimalayaColor.textTertiary(isDark)))
                    .lineLimit(1).minimumScaleFactor(0.75)

                if isAllUnpriced {
                    Text(l10n.usageHeroUnpricedLabel).font(.system(size: 12, weight: .medium)).foregroundStyle(amber).lineLimit(1)
                }
            }

            if isFocused {
                HStack(spacing: 12) {
                    inlineLinkButton(title: l10n.usageHeroFocusedInspectRequests, symbol: "arrow.right", isPrimary: true, isDark: isDark) {
                        viewModel.selectActiveTab(.requests)
                    }
                    if viewModel.hasConversationMetadata {
                        inlineLinkButton(title: l10n.usageHeroFocusedActiveSessions, symbol: nil, isPrimary: false, isDark: isDark) {
                            viewModel.selectActiveTab(.sessions)
                        }
                    }
                    if isPartiallyPriced {
                        signalPill(text: l10n.usageHeroUnpricedIsolatedBadge(metrics.unpricedRequests), tone: .warning, isDark: isDark) {
                            viewModel.drillIntoDiagnosticRequests(.unpriced)
                        }
                    }
                }
            } else if viewModel.isPartiallyPriced {
                signalPill(text: l10n.usageHeroUnpricedIsolatedBadge(viewModel.unpricedRequestCount), tone: .warning, isDark: isDark) {
                    viewModel.drillIntoDiagnosticRequests(.unpriced)
                }
            } else if !viewModel.hasUnpricedRequests && metrics.hasPricedData {
                windowSignalRow(finOps: finOps, isDark: isDark)
            }
        }
    }

    @ViewBuilder
    private func windowSignalRow(finOps: UsageFinOpsSummary, isDark: Bool) -> some View {
        let hasLongContext = finOps.longContextRequestCount > 0 && finOps.longContextSurchargeUSD > .zero
        let hasCacheLoss = finOps.cacheNetSavingsUSD < .zero

        if hasLongContext || hasCacheLoss {
            HStack(spacing: 8) {
                if hasLongContext {
                    let surcharge = UsageViewModel.formatCompactDollarOrZero(finOps.longContextSurchargeUSD, hasPricedData: true)
                    signalPill(text: "\(l10n.usageHabitLongContextSurcharge) +\(surcharge) · \(finOps.longContextRequestCount)", tone: .error, isDark: isDark) {
                        if viewModel.hasConversationMetadata, let peakSessionID = finOps.peakPromptSessionID {
                            viewModel.pushSessionDetail(peakSessionID)
                        } else {
                            viewModel.drillIntoDiagnosticRequests(.longContext)
                        }
                    }
                }
                if hasCacheLoss {
                    let loss = UsageViewModel.formatSignedCostUSD(finOps.cacheNetSavingsUSD, hasPricedData: true)
                    signalPill(text: "\(l10n.usageHabitCacheNetLoss) \(loss)", tone: .error, isDark: isDark) {
                        viewModel.drillIntoDiagnosticRequests(.lowCache)
                    }
                }
            }
        } else if finOps.cacheNetSavingsUSD > .zero {
            let saved = UsageViewModel.formatSignedCostUSD(finOps.cacheNetSavingsUSD, hasPricedData: true)
            signalPill(text: "\(l10n.usageHabitCacheNetSavings) \(saved)", tone: .positive, isDark: isDark, action: nil)
        }
    }

    private func secondaryScalarsStrip(metrics: UsageHeroMetricSnapshot, isDark: Bool) -> some View {
        HStack(alignment: .top, spacing: 28) {
            secondaryScalar(l10n.usageHeroRequestsShortLabel, value: UsageViewModel.formatExactInteger(Int64(metrics.totalRequests)), color: HimalayaColor.textPrimary(isDark), isDark: isDark)
            secondaryScalar(l10n.usageHeroTokensShortLabel, value: UsageViewModel.formatCCSwitchTokens(metrics.totalTokens), color: HimalayaColor.textPrimary(isDark), isDark: isDark)
            secondaryScalar(l10n.usageHeroCacheHitShortLabel, value: UsageViewModel.formatCCSwitchHitRate(metrics.overallCacheHitRate), color: cacheHitColor(for: metrics.overallCacheHitRate, isDark: isDark), isDark: isDark)
        }
    }

    private func secondaryScalar(_ label: String, value: String, color: Color, isDark: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: label).font(.system(size: 11.5, weight: .regular)).foregroundStyle(HimalayaColor.textTertiary(isDark)).lineLimit(1)
            Text(verbatim: value).font(.system(size: 20, weight: .semibold)).monospacedDigit()
                .contentTransition(reduceMotion ? .identity : .numericText()).foregroundStyle(color).lineLimit(1).minimumScaleFactor(0.8)
        }
    }

    // MARK: - 4-Habit Borderless Swiss Rail (C5/C7/C8 Fail-Closed)

    private func buildHabitItems(windowMetrics: UsageHeroMetricSnapshot) -> [UsageHabitRailItem] {
        let finOps = windowMetrics.finOps
        let pricingFailClosed = finOps.hasUnpricedIsolation || !windowMetrics.hasPricedData
        let vm = viewModel
        let unpricedAction: (@MainActor @Sendable () -> Void)? = windowMetrics.unpricedRequests > 0
            ? { @MainActor @Sendable in vm.drillIntoDiagnosticRequests(.unpriced) } : nil

        let cacheItem: UsageHabitRailItem = if pricingFailClosed {
            UsageHabitRailItem(
                label: l10n.usageHabitCacheNetSavings, value: "—",
                meta: windowMetrics.unpricedRequests > 0 ? l10n.usageHabitUnpricedCountMeta(windowMetrics.unpricedRequests) : l10n.usageHabitPricingIncompleteMeta,
                tone: .muted, helpText: l10n.usageFinOpsHelpCacheFormula, a11yValue: "—", action: unpricedAction
            )
        } else {
            {
                let isLoss = finOps.cacheNetSavingsUSD < .zero
                let value = UsageViewModel.formatSignedCostUSD(finOps.cacheNetSavingsUSD, hasPricedData: true)
                let hitPct = UsageViewModel.formatCCSwitchHitRate(windowMetrics.overallCacheHitRate)
                let meta = isLoss
                    ? l10n.usageHabitCacheWriteHitMeta(writeCost: UsageViewModel.formatCompactDollarOrZero(finOps.cacheWriteUSD, hasPricedData: true), hitPct: hitPct)
                    : l10n.usageHabitCacheHitMeta(hitPct)
                let tone: UsageHabitMetricTone = finOps.cacheNetSavingsUSD > .zero ? .positive : (isLoss ? .error : .quiet)
                return UsageHabitRailItem(
                    label: isLoss ? l10n.usageHabitCacheNetLoss : l10n.usageHabitCacheNetSavings,
                    value: value, meta: meta, tone: tone, helpText: l10n.usageFinOpsHelpCacheFormula,
                    a11yValue: "\(value), \(meta)",
                    action: isLoss ? { @MainActor @Sendable in vm.drillIntoDiagnosticRequests(.lowCache) } : nil
                )
            }()
        }

        let longContextItem: UsageHabitRailItem = if pricingFailClosed {
            UsageHabitRailItem(
                label: l10n.usageHabitLongContextSurcharge, value: "—",
                meta: l10n.usageHabitPricingIncompleteMeta, tone: .muted,
                helpText: l10n.usageFinOpsHelpLongContextFormula, a11yValue: "—", action: unpricedAction
            )
        } else {
            {
                let hasSurcharge = finOps.longContextSurchargeUSD > .zero
                let formatted = UsageViewModel.formatCompactDollarOrZero(finOps.longContextSurchargeUSD, hasPricedData: true)
                let value = hasSurcharge ? "+\(formatted)" : formatted
                let peakText = finOps.maxPromptTokens > 0 ? UsageViewModel.formatCCSwitchTokens(finOps.maxPromptTokens) : "—"
                let meta = l10n.usageHabitPeakPromptMeta(peak: peakText, longContextCount: finOps.longContextRequestCount)
                let action: (@MainActor @Sendable () -> Void)? = if vm.hasConversationMetadata, let sid = finOps.peakPromptSessionID {
                    { @MainActor @Sendable in vm.pushSessionDetail(sid) }
                } else if finOps.longContextRequestCount > 0 {
                    { @MainActor @Sendable in vm.drillIntoDiagnosticRequests(.longContext) }
                } else { nil }
                return UsageHabitRailItem(
                    label: l10n.usageHabitLongContextSurcharge, value: value, meta: meta,
                    tone: hasSurcharge ? .error : .quiet, helpText: l10n.usageFinOpsHelpLongContextFormula,
                    a11yValue: "\(value), \(meta)", action: action
                )
            }()
        }

        let subagentItem: UsageHabitRailItem = if !viewModel.hasConversationMetadata {
            UsageHabitRailItem(
                label: l10n.usageHabitSubagentAmplification, value: "—", meta: l10n.usageHabitMetadataOfflineMeta,
                tone: .muted, helpText: l10n.usageHabitMetadataOfflineMeta, a11yValue: "—",
                action: { @MainActor @Sendable in vm.selectActiveTab(.requests) }
            )
        } else {
            {
                let ratio = finOps.subagentAmplificationRatio
                let value = UsageViewModel.formatAmplification(ratio)
                let costSharePct = pricingFailClosed ? "—" : UsageViewModel.formatWholePercent(finOps.subagentCostShare)
                let meta = l10n.usageHabitSubagentMeta(subagentCount: finOps.totalSubagentCount, costSharePct: costSharePct)
                return UsageHabitRailItem(
                    label: l10n.usageHabitSubagentAmplification, value: value, meta: meta,
                    tone: (ratio ?? 0) >= 3.0 ? .warning : .quiet, helpText: meta,
                    a11yValue: "\(value), \(meta)", action: { @MainActor @Sendable in vm.selectActiveTab(.sessions) }
                )
            }()
        }

        let thinkingItem: UsageHabitRailItem = if finOps.thinkingReportedRequestCount > 0, let share = finOps.thinkingShareOfOutput {
            {
                let value = UsageViewModel.formatWholePercent(share)
                let meta = "\(UsageViewModel.formatCCSwitchTokens(finOps.thinkingTokens)) / \(UsageViewModel.formatCCSwitchTokens(windowMetrics.totalOutputTokens))"
                let isHigh = share >= UsageDiagnosticThresholds.highThinkingShareLowerBound
                return UsageHabitRailItem(
                    label: l10n.usageHabitThinkingShare, value: value, meta: meta,
                    tone: isHigh ? .warning : .quiet, helpText: l10n.usageFinOpsHelpThinkingFormula,
                    a11yValue: "\(value), \(meta)",
                    action: { @MainActor @Sendable in isHigh ? vm.drillIntoDiagnosticRequests(.highThinking) : vm.selectAttributionLens(.effortTiers) }
                )
            }()
        } else {
            UsageHabitRailItem(
                label: l10n.usageHabitThinkingShare, value: "—", meta: l10n.usageUnreportedFieldShort,
                tone: .muted, helpText: l10n.usageUnreportedFieldValue, a11yValue: l10n.usageUnreportedFieldValue, action: nil
            )
        }

        return [cacheItem, longContextItem, subagentItem, thinkingItem]
    }

    private func fourHabitSwissRail(windowMetrics: UsageHeroMetricSnapshot, isDark: Bool) -> some View {
        let items = buildHabitItems(windowMetrics: windowMetrics)
        let isFourCols = habitRailLayout.isFourColumns
        return UsageResponsiveQuadGrid(items: items, isFourColumns: isFourCols, wideSpacing: 0, narrowColumnSpacing: 16, narrowRowSpacing: 16) { idx, item in
            UsageHabitRailColumnView(item: item, showLeadingDivider: isFourCols && idx > 0, isDark: isDark, reduceMotion: reduceMotion)
        }
    }

    // MARK: - Editorial Hero Leaf Controls

    private func inlineLinkButton(title: String, symbol: String?, isPrimary: Bool, isDark: Bool, action: @escaping @MainActor @Sendable () -> Void) -> some View {
        let accent = theme.accent
        return UsageAtelierInteractiveButton(
            shape: RoundedRectangle(cornerRadius: 6, style: .continuous),
            visualHeight: 24, minHitHeight: 30, horizontalPadding: 4, haptic: .tap,
            background: { hovered in (hovered && !isPrimary) ? HimalayaColor.hoverNeutral(isDark) : .clear },
            action: action
        ) { hovered in
            let fg = isPrimary ? accent : (hovered ? HimalayaColor.textPrimary(isDark) : HimalayaColor.textSecondary(isDark))
            HStack(spacing: 4) {
                Text(verbatim: title).font(.system(size: 12, weight: isPrimary ? .semibold : .medium))
                    .foregroundStyle(fg).underline(isPrimary && hovered).lineLimit(1)
                if let symbol { HimalayaIcon(symbol, size: 10).foregroundStyle(fg).accessibilityHidden(true) }
            }
        }
    }

    @ViewBuilder
    private func signalPill(text: String, tone: UsageHabitMetricTone, isDark: Bool, action: (@MainActor @Sendable () -> Void)?) -> some View {
        let color = tone.color(isDark: isDark)
        let shape = Capsule(style: .continuous)
        if let action {
            UsageAtelierInteractiveButton(
                shape: shape, visualHeight: HimalayaControlHeight.badge, minHitHeight: 30,
                horizontalPadding: 10, haptic: .tap,
                background: { color.opacity($0 ? 0.16 : 0.10) },
                border: { _ in color.opacity(0.28) },
                action: action
            ) { _ in
                HStack(spacing: 4) {
                    Text(verbatim: text).font(.system(size: 11.5, weight: .medium)).monospacedDigit().foregroundStyle(color).lineLimit(1)
                    HimalayaIcon("arrow.up.right", size: 9).foregroundStyle(color.opacity(0.85)).accessibilityHidden(true)
                }
            }
        } else {
            Text(verbatim: text).font(.system(size: 11.5, weight: .medium)).monospacedDigit().foregroundStyle(color).lineLimit(1)
                .padding(.horizontal, 10).frame(height: HimalayaControlHeight.badge)
                .background(color.opacity(0.10), in: shape)
                .overlay(shape.strokeBorder(color.opacity(0.24), lineWidth: 1))
        }
    }
}

private struct UsageHabitRailItem {
    let label: String; let value: String; let meta: String; let tone: UsageHabitMetricTone
    let helpText: String; let a11yValue: String; let action: (@MainActor @Sendable () -> Void)?
}

private struct UsageHabitRailColumnView: View {
    let item: UsageHabitRailItem; let showLeadingDivider: Bool; let isDark: Bool; let reduceMotion: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            if showLeadingDivider {
                Rectangle().fill(HimalayaColor.borderSubtle(isDark)).frame(width: 1).padding(.vertical, 2).padding(.trailing, 18)
            }
            if let action = item.action {
                UsageAtelierInteractiveButton(
                    shape: RoundedRectangle(cornerRadius: 8, style: .continuous),
                    horizontalPadding: 6, verticalPadding: 4, fillWidth: true, haptic: .tap,
                    background: { $0 ? HimalayaColor.hoverNeutral(isDark) : .clear }, action: action
                ) { columnContent(isHovered: $0, showArrow: true) }
                .help(item.helpText).accessibilityLabel(item.label).accessibilityValue(item.a11yValue)
            } else {
                columnContent(isHovered: false, showArrow: false)
                    .padding(.horizontal, 6).padding(.vertical, 4).frame(maxWidth: .infinity, alignment: .leading)
                    .help(item.helpText).accessibilityElement(children: .combine)
                    .accessibilityLabel(item.label).accessibilityValue(item.a11yValue)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func columnContent(isHovered: Bool, showArrow: Bool) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 5) {
                Circle().fill(item.tone.color(isDark: isDark, forDot: true)).frame(width: 6, height: 6)
                Text(verbatim: item.label).font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(isHovered ? HimalayaColor.textPrimary(isDark) : HimalayaColor.textSecondary(isDark)).lineLimit(1)
                if showArrow && isHovered {
                    HimalayaIcon("arrow.up.right", size: 9).foregroundStyle(HimalayaColor.textTertiary(isDark)).accessibilityHidden(true)
                }
            }
            Text(verbatim: item.value).font(.system(size: 20, weight: .semibold)).monospacedDigit()
                .contentTransition(reduceMotion ? .identity : .numericText())
                .foregroundStyle(item.tone.color(isDark: isDark)).lineLimit(1).minimumScaleFactor(0.78)
            Text(verbatim: item.meta).font(.system(size: 11, weight: .regular)).monospacedDigit()
                .foregroundStyle(HimalayaColor.textTertiary(isDark)).lineLimit(1).truncationMode(.tail)
        }
    }
}

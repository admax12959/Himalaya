import Foundation
import HimalayaCore
import HimalayaDesign
import SwiftUI

// MARK: - Explicit Hover Phase for Hero Controls (Zero Loose Booleans)

private enum UsageHeroControlHoverPhase: Equatable, Sendable {
    case idle
    case hovered
}

private enum UsageHabitMetricTone: Equatable, Sendable {
    case positive
    case warning
    case error
    case quiet
    case muted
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
        case .preset(let preset):
            return l10n.usageRangePresetLabel(preset)
        case .custom(let range):
            let start = range.startDay.count >= 10 ? String(range.startDay.dropFirst(5)) : range.startDay
            let end = range.endDay.count >= 10 ? String(range.endDay.dropFirst(5)) : range.endDay
            return range.startDay == range.endDay ? start : "\(start) – \(end)"
        }
    }

    private func focusedEyebrowLabel(for focus: UsageTrendBucketFocus) -> String {
        let bucketID = focus.bucketID
        if focus.isHourly, bucketID.count >= 13, let tIdx = bucketID.firstIndex(of: "T") {
            let hourPart = bucketID[bucketID.index(after: tIdx)...]
            let hourInt = Int(hourPart) ?? 0
            let nextHour = (hourInt + 1) % 24
            let hh = hourInt >= 10 ? "\(hourInt)" : "0\(hourInt)"
            let nextHH = nextHour >= 10 ? "\(nextHour)" : "0\(nextHour)"
            let span = "\(hh):00–\(nextHH):00"
            if let custom = viewModel.customDateRange, custom.dayCount > 1 {
                let dayPrefix = String(bucketID[..<tIdx])
                let shortDay = dayPrefix.count >= 10 ? String(dayPrefix.dropFirst(5)) : dayPrefix
                return "\(shortDay) \(span)"
            }
            return span
        }
        return bucketID
    }

    private func cacheHitColor(for rate: Double?, isDark: Bool) -> Color {
        switch UsageCacheTone.classify(rate) {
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

    var body: some View {
        let isDark = colorScheme == .dark
        let windowMetrics = viewModel.heroMetrics

        if windowMetrics.totalRequests == 0 && viewModel.focusedBucket == nil {
            emptyWindowHero(isDark: isDark)
        } else {
            populatedHero(isDark: isDark, windowMetrics: windowMetrics)
        }
    }

    // MARK: - Calm Minimal Empty Window State

    @ViewBuilder
    private func emptyWindowHero(isDark: Bool) -> some View {
        VStack(spacing: 14) {
            Text(l10n.usageEmptyWindowForSelection(activeRangeDisplayLabel))
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(HimalayaColor.textSecondary(isDark))
                .multilineTextAlignment(.center)

            HStack(spacing: 10) {
                if viewModel.selectedPresetSelection != .all {
                    HimalayaPrimaryButton(l10n.usageRangePresetLabel(.all)) {
                        viewModel.selectPresetRange(.all)
                    }
                }

                HimalayaSecondaryButton(
                    l10n.usageScanAction,
                    systemImage: "arrow.clockwise",
                    isLoading: viewModel.isScanning
                ) {
                    viewModel.manualRescan()
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 48)
    }

    // MARK: - Populated Borderless Editorial Hero

    private func isPartiallyPricedCoverage(_ coverage: UsagePricingCoverageState) -> Bool {
        if case .partiallyPriced = coverage { return true }
        return false
    }

    private func makeSpectrumContextNote(isFocused: Bool) -> String? {
        var parts: [String] = []
        if isFocused {
            parts.append(l10n.usageHeroWindowAggregateNote)
        }
        if viewModel.isPartiallyPriced {
            parts.append(l10n.usageHeroPricedSubsetOnlyNote(viewModel.pricedRequestCount))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    @ViewBuilder
    private func populatedHero(isDark: Bool, windowMetrics: UsageHeroMetricSnapshot) -> some View {
        let focus = viewModel.focusedBucket
        let isFocused = focus != nil
        let metrics = viewModel.focusedHeroMetrics
        let eyebrow = focus.map(focusedEyebrowLabel(for:)) ?? activeRangeDisplayLabel
        let isAllUnpriced = metrics.pricingCoverage == .completelyUnpriced
        let isPartiallyPriced = isPartiallyPricedCoverage(metrics.pricingCoverage)
        let costText: String = (isAllUnpriced || !metrics.hasPricedData)
            ? "—"
            : UsageViewModel.formatCostUSD(metrics.totalCostUSD)
        let spectrumContextNote = makeSpectrumContextNote(isFocused: isFocused)

        VStack(alignment: .leading, spacing: 24) {
            // 1. Top Editorial Row: Primary Big Cost + 3 Secondary Scalars
            if topRowLayout.isStacked {
                VStack(alignment: .leading, spacing: 18) {
                    primaryCostBlock(
                        eyebrow: eyebrow,
                        costText: costText,
                        isAllUnpriced: isAllUnpriced,
                        isPartiallyPriced: isPartiallyPriced,
                        isFocused: isFocused,
                        metrics: metrics,
                        isDark: isDark
                    )
                    secondaryScalarsStrip(metrics: metrics, isDark: isDark)
                }
            } else {
                HStack(alignment: .bottom, spacing: 24) {
                    primaryCostBlock(
                        eyebrow: eyebrow,
                        costText: costText,
                        isAllUnpriced: isAllUnpriced,
                        isPartiallyPriced: isPartiallyPriced,
                        isFocused: isFocused,
                        metrics: metrics,
                        isDark: isDark
                    )
                    Spacer(minLength: 16)
                    secondaryScalarsStrip(metrics: metrics, isDark: isDark)
                }
            }

            // 2. Inline 8pt 4-Bucket Cost Spectrum (C5 priced-subset / C6 window aggregate note)
            let anatomy = viewModel.overviewCostAnatomySnapshot(l10n: l10n)
            if !anatomy.buckets.isEmpty {
                UsageCostSpectrumInlineView(
                    anatomy: anatomy,
                    contextNote: spectrumContextNote,
                    l10n: l10n,
                    isDark: isDark
                )
            }

            // 3. Borderless 4-Habit Swiss Rail (always window-level per C6)
            VStack(alignment: .leading, spacing: 0) {
                Rectangle()
                    .fill(HimalayaColor.borderSubtle(isDark))
                    .frame(height: 1)
                    .padding(.bottom, 18)

                fourHabitSwissRail(windowMetrics: windowMetrics, isDark: isDark)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { width in
            guard width > 0 else { return }
            let nextTop = UsageFinOpsLedgerLayoutMachine.next(from: topRowLayout, width: Double(width))
            if topRowLayout != nextTop {
                topRowLayout = nextTop
            }
            let nextRail = UsageCostAnatomyLegendLayoutMachine.next(from: habitRailLayout, width: Double(width))
            if habitRailLayout != nextRail {
                habitRailLayout = nextRail
            }
        }
    }

    @ViewBuilder
    private func primaryCostBlock(
        eyebrow: String,
        costText: String,
        isAllUnpriced: Bool,
        isPartiallyPriced: Bool,
        isFocused: Bool,
        metrics: UsageHeroMetricSnapshot,
        isDark: Bool
    ) -> some View {
        let amber = HimalayaColor.statusAmber(isDark)
        let finOps = viewModel.heroMetrics.finOps

        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: eyebrow)
                .font(.system(size: 11.5, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(isFocused ? theme.accent : HimalayaColor.textTertiary(isDark))
                .lineLimit(1)

            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(verbatim: costText)
                    .font(.system(size: 40, weight: .semibold))
                    .tracking(-1.2)
                    .monospacedDigit()
                    .contentTransition(reduceMotion ? .identity : .numericText())
                    .foregroundStyle(
                        isAllUnpriced
                            ? amber
                            : (metrics.hasPricedData ? HimalayaColor.textPrimary(isDark) : HimalayaColor.textTertiary(isDark))
                    )
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)

                if isAllUnpriced {
                    Text(l10n.usageHeroUnpricedLabel)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(amber)
                        .lineLimit(1)
                }
            }

            // Contextual focused-bucket quick navigation (C6) or window-level signal pills (C5)
            if isFocused {
                HStack(spacing: 12) {
                    UsageHeroInlineLinkButton(
                        title: l10n.usageHeroFocusedInspectRequests,
                        trailingSymbol: "arrow.right",
                        accent: theme.accent,
                        isPrimary: true,
                        isDark: isDark
                    ) {
                        viewModel.selectActiveTab(.requests)
                    }

                    if viewModel.hasConversationMetadata {
                        UsageHeroInlineLinkButton(
                            title: l10n.usageHeroFocusedActiveSessions,
                            trailingSymbol: nil,
                            accent: theme.accent,
                            isPrimary: false,
                            isDark: isDark
                        ) {
                            viewModel.selectActiveTab(.sessions)
                        }
                    }

                    if isPartiallyPriced {
                        UsageHeroSignalPill(
                            text: l10n.usageHeroUnpricedIsolatedBadge(metrics.unpricedRequests),
                            tone: .warning,
                            isDark: isDark,
                            action: { viewModel.drillIntoDiagnosticRequests(.unpriced) }
                        )
                    }
                }
            } else if viewModel.isPartiallyPriced {
                UsageHeroSignalPill(
                    text: l10n.usageHeroUnpricedIsolatedBadge(viewModel.unpricedRequestCount),
                    tone: .warning,
                    isDark: isDark,
                    action: { viewModel.drillIntoDiagnosticRequests(.unpriced) }
                )
            } else if !viewModel.hasUnpricedRequests && metrics.hasPricedData {
                windowSignalRow(finOps: finOps, isDark: isDark)
            }
        }
    }

    @ViewBuilder
    private func windowSignalRow(finOps: UsageFinOpsSummary, isDark: Bool) -> some View {
        let hasLongContext = finOps.longContextRequestCount > 0 && finOps.longContextSurchargeUSD > .zero
        let hasCacheLoss = finOps.cacheNetSavingsUSD < .zero
        let hasCacheSavings = finOps.cacheNetSavingsUSD > .zero

        if hasLongContext || hasCacheLoss {
            HStack(spacing: 8) {
                if hasLongContext {
                    let surcharge = UsageViewModel.formatCompactDollarOrZero(finOps.longContextSurchargeUSD, hasPricedData: true)
                    UsageHeroSignalPill(
                        text: "\(l10n.usageHabitLongContextSurcharge) +\(surcharge) · \(finOps.longContextRequestCount)",
                        tone: .error,
                        isDark: isDark,
                        action: {
                            if viewModel.hasConversationMetadata, let peakSessionID = finOps.peakPromptSessionID {
                                viewModel.pushSessionDetail(peakSessionID)
                            } else {
                                viewModel.drillIntoDiagnosticRequests(.longContext)
                            }
                        }
                    )
                }

                if hasCacheLoss {
                    let loss = UsageViewModel.formatSignedCostUSD(finOps.cacheNetSavingsUSD, hasPricedData: true)
                    UsageHeroSignalPill(
                        text: "\(l10n.usageHabitCacheNetLoss) \(loss)",
                        tone: .error,
                        isDark: isDark,
                        action: { viewModel.drillIntoDiagnosticRequests(.lowCache) }
                    )
                }
            }
        } else if hasCacheSavings {
            let saved = UsageViewModel.formatSignedCostUSD(finOps.cacheNetSavingsUSD, hasPricedData: true)
            UsageHeroSignalPill(
                text: "\(l10n.usageHabitCacheNetSavings) \(saved)",
                tone: .positive,
                isDark: isDark,
                action: nil
            )
        }
    }

    @ViewBuilder
    private func secondaryScalarsStrip(metrics: UsageHeroMetricSnapshot, isDark: Bool) -> some View {
        HStack(alignment: .top, spacing: 28) {
            UsageHeroSecondaryScalar(
                label: l10n.usageHeroRequestsShortLabel,
                value: UsageViewModel.formatExactInteger(Int64(metrics.totalRequests)),
                valueColor: HimalayaColor.textPrimary(isDark),
                isDark: isDark,
                reduceMotion: reduceMotion
            )

            UsageHeroSecondaryScalar(
                label: l10n.usageHeroTokensShortLabel,
                value: UsageViewModel.formatCCSwitchTokens(metrics.totalTokens),
                valueColor: HimalayaColor.textPrimary(isDark),
                isDark: isDark,
                reduceMotion: reduceMotion
            )

            UsageHeroSecondaryScalar(
                label: l10n.usageHeroCacheHitShortLabel,
                value: UsageViewModel.formatCCSwitchHitRate(metrics.overallCacheHitRate),
                valueColor: cacheHitColor(for: metrics.overallCacheHitRate, isDark: isDark),
                isDark: isDark,
                reduceMotion: reduceMotion
            )
        }
    }

    // MARK: - 4-Habit Borderless Swiss Rail (C5/C7/C8 Fail-Closed)

    private func makeCacheHabitItem(
        windowMetrics: UsageHeroMetricSnapshot,
        pricingFailClosed: Bool
    ) -> UsageHabitRailItem {
        let finOps = windowMetrics.finOps
        if pricingFailClosed {
            let meta = windowMetrics.unpricedRequests > 0
                ? l10n.usageHabitUnpricedCountMeta(windowMetrics.unpricedRequests)
                : l10n.usageHabitPricingIncompleteMeta
            let action: (@MainActor () -> Void)?
            if windowMetrics.unpricedRequests > 0 {
                action = { viewModel.drillIntoDiagnosticRequests(.unpriced) }
            } else {
                action = nil
            }
            return UsageHabitRailItem(
                label: l10n.usageHabitCacheNetSavings,
                value: "—",
                meta: meta,
                tone: .muted,
                helpText: l10n.usageFinOpsHelpCacheFormula,
                accessibilityValueText: "—",
                action: action
            )
        }
        let isLoss = finOps.cacheNetSavingsUSD < .zero
        let label = isLoss ? l10n.usageHabitCacheNetLoss : l10n.usageHabitCacheNetSavings
        let value = UsageViewModel.formatSignedCostUSD(finOps.cacheNetSavingsUSD, hasPricedData: true)
        let hitPct = UsageViewModel.formatCCSwitchHitRate(windowMetrics.overallCacheHitRate)
        let meta: String
        if isLoss {
            meta = l10n.usageHabitCacheWriteHitMeta(
                writeCost: UsageViewModel.formatCompactDollarOrZero(finOps.cacheWriteUSD, hasPricedData: true),
                hitPct: hitPct
            )
        } else {
            meta = l10n.usageHabitCacheHitMeta(hitPct)
        }
        let tone: UsageHabitMetricTone
        if finOps.cacheNetSavingsUSD > .zero {
            tone = .positive
        } else if finOps.cacheNetSavingsUSD < .zero {
            tone = .error
        } else {
            tone = .quiet
        }
        let action: (@MainActor () -> Void)?
        if isLoss {
            action = { viewModel.drillIntoDiagnosticRequests(.lowCache) }
        } else {
            action = nil
        }
        return UsageHabitRailItem(
            label: label,
            value: value,
            meta: meta,
            tone: tone,
            helpText: l10n.usageFinOpsHelpCacheFormula,
            accessibilityValueText: "\(value), \(meta)",
            action: action
        )
    }

    private func makeLongContextHabitItem(
        windowMetrics: UsageHeroMetricSnapshot,
        pricingFailClosed: Bool
    ) -> UsageHabitRailItem {
        let finOps = windowMetrics.finOps
        if pricingFailClosed {
            let action: (@MainActor () -> Void)?
            if windowMetrics.unpricedRequests > 0 {
                action = { viewModel.drillIntoDiagnosticRequests(.unpriced) }
            } else {
                action = nil
            }
            return UsageHabitRailItem(
                label: l10n.usageHabitLongContextSurcharge,
                value: "—",
                meta: l10n.usageHabitPricingIncompleteMeta,
                tone: .muted,
                helpText: l10n.usageFinOpsHelpLongContextFormula,
                accessibilityValueText: "—",
                action: action
            )
        }
        let hasSurcharge = finOps.longContextSurchargeUSD > .zero
        let formattedSurcharge = UsageViewModel.formatCompactDollarOrZero(
            finOps.longContextSurchargeUSD,
            hasPricedData: true
        )
        let value = hasSurcharge ? "+\(formattedSurcharge)" : formattedSurcharge
        let peakText = finOps.maxPromptTokens > 0
            ? UsageViewModel.formatCCSwitchTokens(finOps.maxPromptTokens)
            : "—"
        let meta = l10n.usageHabitPeakPromptMeta(
            peak: peakText,
            longContextCount: finOps.longContextRequestCount
        )
        let action: (@MainActor () -> Void)?
        if viewModel.hasConversationMetadata, let peakSessionID = finOps.peakPromptSessionID {
            action = { viewModel.pushSessionDetail(peakSessionID) }
        } else if finOps.longContextRequestCount > 0 {
            action = { viewModel.drillIntoDiagnosticRequests(.longContext) }
        } else {
            action = nil
        }
        return UsageHabitRailItem(
            label: l10n.usageHabitLongContextSurcharge,
            value: value,
            meta: meta,
            tone: hasSurcharge ? .error : .quiet,
            helpText: l10n.usageFinOpsHelpLongContextFormula,
            accessibilityValueText: "\(value), \(meta)",
            action: action
        )
    }

    private func makeSubagentHabitItem(
        windowMetrics: UsageHeroMetricSnapshot,
        pricingFailClosed: Bool
    ) -> UsageHabitRailItem {
        let finOps = windowMetrics.finOps
        guard viewModel.hasConversationMetadata else {
            return UsageHabitRailItem(
                label: l10n.usageHabitSubagentAmplification,
                value: "—",
                meta: l10n.usageHabitMetadataOfflineMeta,
                tone: .muted,
                helpText: l10n.usageHabitMetadataOfflineMeta,
                accessibilityValueText: "—",
                action: { viewModel.selectActiveTab(.requests) }
            )
        }
        let ratio = finOps.subagentAmplificationRatio
        let value = UsageViewModel.formatAmplification(ratio)
        let costSharePct = pricingFailClosed
            ? "—"
            : UsageViewModel.formatWholePercent(finOps.subagentCostShare)
        let meta = l10n.usageHabitSubagentMeta(
            subagentCount: finOps.totalSubagentCount,
            costSharePct: costSharePct
        )
        let tone: UsageHabitMetricTone = (ratio ?? 0) >= 3.0 ? .warning : .quiet
        return UsageHabitRailItem(
            label: l10n.usageHabitSubagentAmplification,
            value: value,
            meta: meta,
            tone: tone,
            helpText: meta,
            accessibilityValueText: "\(value), \(meta)",
            action: { viewModel.selectActiveTab(.sessions) }
        )
    }

    private func makeThinkingHabitItem(
        windowMetrics: UsageHeroMetricSnapshot
    ) -> UsageHabitRailItem {
        let finOps = windowMetrics.finOps
        guard finOps.thinkingReportedRequestCount > 0,
              let share = finOps.thinkingShareOfOutput else {
            return UsageHabitRailItem(
                label: l10n.usageHabitThinkingShare,
                value: "—",
                meta: l10n.usageUnreportedFieldShort,
                tone: .muted,
                helpText: l10n.usageUnreportedFieldValue,
                accessibilityValueText: l10n.usageUnreportedFieldValue,
                action: nil
            )
        }
        let value = UsageViewModel.formatWholePercent(share)
        let thinkStr = UsageViewModel.formatCCSwitchTokens(finOps.thinkingTokens)
        let outStr = UsageViewModel.formatCCSwitchTokens(windowMetrics.totalOutputTokens)
        let meta = "\(thinkStr) / \(outStr)"
        let isHigh = share >= UsageDiagnosticThresholds.highThinkingShareLowerBound
        return UsageHabitRailItem(
            label: l10n.usageHabitThinkingShare,
            value: value,
            meta: meta,
            tone: isHigh ? .warning : .quiet,
            helpText: l10n.usageFinOpsHelpThinkingFormula,
            accessibilityValueText: "\(value), \(meta)",
            action: {
                if isHigh {
                    viewModel.drillIntoDiagnosticRequests(.highThinking)
                } else {
                    viewModel.selectAttributionLens(.effortTiers)
                }
            }
        )
    }

    @ViewBuilder
    private func fourHabitSwissRail(windowMetrics: UsageHeroMetricSnapshot, isDark: Bool) -> some View {
        let pricingFailClosed = windowMetrics.finOps.hasUnpricedIsolation || !windowMetrics.hasPricedData
        let habit1 = makeCacheHabitItem(windowMetrics: windowMetrics, pricingFailClosed: pricingFailClosed)
        let habit2 = makeLongContextHabitItem(windowMetrics: windowMetrics, pricingFailClosed: pricingFailClosed)
        let habit3 = makeSubagentHabitItem(windowMetrics: windowMetrics, pricingFailClosed: pricingFailClosed)
        let habit4 = makeThinkingHabitItem(windowMetrics: windowMetrics)

        if habitRailLayout.isFourColumns {
            HStack(alignment: .top, spacing: 0) {
                UsageHabitRailColumnView(item: habit1, showLeadingDivider: false, isDark: isDark, reduceMotion: reduceMotion)
                UsageHabitRailColumnView(item: habit2, showLeadingDivider: true, isDark: isDark, reduceMotion: reduceMotion)
                UsageHabitRailColumnView(item: habit3, showLeadingDivider: true, isDark: isDark, reduceMotion: reduceMotion)
                UsageHabitRailColumnView(item: habit4, showLeadingDivider: true, isDark: isDark, reduceMotion: reduceMotion)
            }
        } else {
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .top, spacing: 16) {
                    UsageHabitRailColumnView(item: habit1, showLeadingDivider: false, isDark: isDark, reduceMotion: reduceMotion)
                    UsageHabitRailColumnView(item: habit2, showLeadingDivider: false, isDark: isDark, reduceMotion: reduceMotion)
                }
                HStack(alignment: .top, spacing: 16) {
                    UsageHabitRailColumnView(item: habit3, showLeadingDivider: false, isDark: isDark, reduceMotion: reduceMotion)
                    UsageHabitRailColumnView(item: habit4, showLeadingDivider: false, isDark: isDark, reduceMotion: reduceMotion)
                }
            }
        }
    }
}

// MARK: - Editorial Hero Leaf Subviews

private struct UsageHeroSecondaryScalar: View {
    let label: String
    let value: String
    let valueColor: Color
    let isDark: Bool
    let reduceMotion: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: label)
                .font(.system(size: 11.5, weight: .regular))
                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                .lineLimit(1)

            Text(verbatim: value)
                .font(.system(size: 20, weight: .semibold))
                .monospacedDigit()
                .contentTransition(reduceMotion ? .identity : .numericText())
                .foregroundStyle(valueColor)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
    }
}

private struct UsageHeroInlineLinkButton: View {
    let title: String
    let trailingSymbol: String?
    let accent: Color
    let isPrimary: Bool
    let isDark: Bool
    let action: @MainActor () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hoverPhase: UsageHeroControlHoverPhase = .idle
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        let fgColor: Color = if isPrimary {
            accent
        } else if hoverPhase == .hovered {
            HimalayaColor.textPrimary(isDark)
        } else {
            HimalayaColor.textSecondary(isDark)
        }

        Button {
            HimalayaHaptics.tap()
            action()
        } label: {
            HStack(spacing: 4) {
                Text(verbatim: title)
                    .font(.system(size: 12, weight: isPrimary ? .semibold : .medium))
                    .foregroundStyle(fgColor)
                    .underline(isPrimary && hoverPhase == .hovered)
                    .lineLimit(1)

                if let trailingSymbol {
                    HimalayaIcon(trailingSymbol, size: 10)
                        .foregroundStyle(fgColor)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 4)
            .frame(height: 24)
            .background(
                hoverPhase == .hovered && !isPrimary ? HimalayaColor.hoverNeutral(isDark) : Color.clear,
                in: shape
            )
            .overlay(HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused))
            .frame(minHeight: 30)
            .contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .focusEffectDisabled()
        .focused($isFocused)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: hoverPhase)
        .onHover { hovering in
            hoverPhase = hovering ? .hovered : .idle
        }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }
}

private struct UsageHeroSignalPill: View {
    let text: String
    let tone: UsageHabitMetricTone
    let isDark: Bool
    let action: (@MainActor () -> Void)?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hoverPhase: UsageHeroControlHoverPhase = .idle
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    private func toneColor() -> Color {
        switch tone {
        case .positive:
            return HimalayaColor.statusGreen(isDark)
        case .warning:
            return HimalayaColor.statusAmber(isDark)
        case .error:
            return HimalayaColor.statusRed(isDark)
        case .quiet, .muted:
            return HimalayaColor.textSecondary(isDark)
        }
    }

    var body: some View {
        let color = toneColor()
        let shape = Capsule(style: .continuous)

        if let action {
            Button {
                HimalayaHaptics.tap()
                action()
            } label: {
                HStack(spacing: 4) {
                    Text(verbatim: text)
                        .font(.system(size: 11.5, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(color)
                        .lineLimit(1)
                    HimalayaIcon("arrow.up.right", size: 9)
                        .foregroundStyle(color.opacity(0.85))
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, 10)
                .frame(height: HimalayaControlHeight.badge)
                .background(color.opacity(hoverPhase == .hovered ? 0.16 : 0.10), in: shape)
                .overlay(
                    ZStack {
                        shape.strokeBorder(color.opacity(0.28), lineWidth: 1)
                        HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused)
                    }
                )
                .frame(minHeight: 30)
                .contentShape(Rectangle())
            }
            .buttonStyle(HimalayaPressButtonStyle())
            .focusEffectDisabled()
            .focused($isFocused)
            .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: hoverPhase)
            .onHover { hovering in
                hoverPhase = hovering ? .hovered : .idle
            }
            .onChange(of: isFocused) { _, focused in
                isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
            }
        } else {
            Text(verbatim: text)
                .font(.system(size: 11.5, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(color)
                .lineLimit(1)
                .padding(.horizontal, 10)
                .frame(height: HimalayaControlHeight.badge)
                .background(color.opacity(0.10), in: shape)
                .overlay(shape.strokeBorder(color.opacity(0.24), lineWidth: 1))
        }
    }
}

private struct UsageHabitRailItem {
    let label: String
    let value: String
    let meta: String
    let tone: UsageHabitMetricTone
    let helpText: String
    let accessibilityValueText: String
    let action: (@MainActor () -> Void)?
}

private struct UsageHabitRailColumnView: View {
    let item: UsageHabitRailItem
    let showLeadingDivider: Bool
    let isDark: Bool
    let reduceMotion: Bool

    @State private var hoverPhase: UsageHeroControlHoverPhase = .idle
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    private func dotColor() -> Color {
        switch item.tone {
        case .positive:
            return HimalayaColor.statusGreen(isDark)
        case .warning:
            return HimalayaColor.statusAmber(isDark)
        case .error:
            return HimalayaColor.statusRed(isDark)
        case .quiet, .muted:
            return HimalayaColor.borderControl(isDark)
        }
    }

    private func valueColor() -> Color {
        switch item.tone {
        case .positive:
            return HimalayaColor.statusGreen(isDark)
        case .warning:
            return HimalayaColor.statusAmber(isDark)
        case .error:
            return HimalayaColor.statusRed(isDark)
        case .quiet:
            return HimalayaColor.textPrimary(isDark)
        case .muted:
            return HimalayaColor.textTertiary(isDark)
        }
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        let isInteractive = item.action != nil
        let isHovered = hoverPhase == .hovered && isInteractive

        HStack(alignment: .top, spacing: 0) {
            if showLeadingDivider {
                Rectangle()
                    .fill(HimalayaColor.borderSubtle(isDark))
                    .frame(width: 1)
                    .padding(.vertical, 2)
                    .padding(.trailing, 18)
            }

            if let action = item.action {
                Button {
                    HimalayaHaptics.tap()
                    action()
                } label: {
                    columnContent(isHovered: isHovered, showArrow: true)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 4)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            isHovered ? HimalayaColor.hoverNeutral(isDark) : Color.clear,
                            in: shape
                        )
                        .overlay(HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused))
                        .contentShape(Rectangle())
                }
                .buttonStyle(HimalayaPressButtonStyle())
                .focusEffectDisabled()
                .focused($isFocused)
                .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isHovered)
                .onHover { hovering in
                    hoverPhase = hovering ? .hovered : .idle
                }
                .onChange(of: isFocused) { _, focused in
                    isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
                }
                .help(item.helpText)
                .accessibilityLabel(item.label)
                .accessibilityValue(item.accessibilityValueText)
            } else {
                columnContent(isHovered: false, showArrow: false)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .help(item.helpText)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(item.label)
                    .accessibilityValue(item.accessibilityValueText)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func columnContent(isHovered: Bool, showArrow: Bool) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 5) {
                Circle()
                    .fill(dotColor())
                    .frame(width: 6, height: 6)

                Text(verbatim: item.label)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(
                        isHovered
                            ? HimalayaColor.textPrimary(isDark)
                            : HimalayaColor.textSecondary(isDark)
                    )
                    .lineLimit(1)

                if showArrow && isHovered {
                    HimalayaIcon("arrow.up.right", size: 9)
                        .foregroundStyle(HimalayaColor.textTertiary(isDark))
                        .accessibilityHidden(true)
                }
            }

            Text(verbatim: item.value)
                .font(.system(size: 20, weight: .semibold))
                .monospacedDigit()
                .contentTransition(reduceMotion ? .identity : .numericText())
                .foregroundStyle(valueColor())
                .lineLimit(1)
                .minimumScaleFactor(0.78)

            Text(verbatim: item.meta)
                .font(.system(size: 11, weight: .regular))
                .monospacedDigit()
                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                .lineLimit(1)
                .truncationMode(.tail)
        }
    }
}

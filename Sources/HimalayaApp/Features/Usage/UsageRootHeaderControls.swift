import Foundation
import HimalayaCore
import HimalayaDesign
import HimalayaInfra
import SwiftUI

// MARK: - Explicit Header Popover & Hover Enums (Zero Loose Booleans)

internal enum UsageHeaderPopover: Equatable, Sendable {
    case none
    case pricing
    case customDate

    var isPricingPresented: Bool {
        get { self == .pricing }
        set {
            if newValue {
                self = .pricing
            } else if self == .pricing {
                self = .none
            }
        }
    }

    var isCustomDatePresented: Bool {
        get { self == .customDate }
        set {
            if newValue {
                self = .customDate
            } else if self == .customDate {
                self = .none
            }
        }
    }
}

private enum UsageHeaderHoverPhase: Equatable, Sendable {
    case idle
    case hovered
}

// MARK: - Center Slot: Single-Row 0px-CLS Segmented Tab Switcher (`[Overview | Sessions N | Requests N]`)

internal struct UsageHeaderTabSwitcher: View {
    @Bindable var viewModel: UsageViewModel
    let l10n: L10n

    var body: some View {
        let sessionCount = UsageViewModel.formatExactInteger(Int64(viewModel.heroMetrics.sessionCount))
        let reqCount = UsageViewModel.formatExactInteger(Int64(viewModel.heroMetrics.totalRequests))
        let options: [HimalayaSegmentedOption<UsageViewTab>] = [
            HimalayaSegmentedOption(.overview, title: l10n.usageHeaderTabOverview),
            HimalayaSegmentedOption(.sessions, title: l10n.usageHeaderTabSessions(sessionCount)),
            HimalayaSegmentedOption(.requests, title: l10n.usageHeaderTabRequests(reqCount))
        ]

        HimalayaSegmentedControl(options: options, selection: $viewModel.activeTab)
            .monospacedDigit()
    }
}

// MARK: - Trailing Slot Cluster (Pricing Chain Status + Scan/Cancel + Export Menu + Methodology Help)

internal struct UsageHeaderTrailingControls: View {
    let viewModel: UsageViewModel
    let l10n: L10n
    let showMethodologyHelp: Bool

    init(
        viewModel: UsageViewModel,
        l10n: L10n,
        showMethodologyHelp: Bool = true
    ) {
        self.viewModel = viewModel
        self.l10n = l10n
        self.showMethodologyHelp = showMethodologyHelp
    }

    var body: some View {
        HStack(spacing: 6) {
            if showMethodologyHelp {
                UsageHeaderMethodologyHelpTrigger(l10n: l10n)
            }

            UsagePricingStatusPopoverTrigger(viewModel: viewModel, l10n: l10n)

            UsageHeaderScanActionButton(viewModel: viewModel, l10n: l10n)

            UsageHeaderExportMenuButton(viewModel: viewModel, l10n: l10n)
        }
    }
}

// MARK: - Pricing Chain Status Pill + C1/C2 Honest 3-Tier Popover

internal struct UsagePricingStatusPopoverTrigger: View {
    let viewModel: UsageViewModel
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var activePopover: UsageHeaderPopover = .none
    @State private var hoverPhase: UsageHeaderHoverPhase = .idle
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    private func dotColor(for tone: StatusDotTone, isDark: Bool) -> Color {
        switch tone {
        case .green:
            return HimalayaColor.statusGreen(isDark)
        case .amber:
            return HimalayaColor.statusAmber(isDark)
        case .red:
            return HimalayaColor.statusRed(isDark)
        case .neutral:
            return HimalayaColor.textTertiary(isDark)
        }
    }

    private func coverageSummaryText() -> String {
        let total = viewModel.heroMetrics.totalRequests
        guard total > 0 else { return l10n.usagePricingCoverageEmpty }
        let priced = viewModel.pricedRequestCount
        let unpriced = viewModel.unpricedRequestCount
        let pct = UsageViewModel.formatWholePercent(Double(priced) / Double(total))
        return l10n.usagePricingCoverageSummary(
            priced: UsageViewModel.formatExactInteger(Int64(priced)),
            total: UsageViewModel.formatExactInteger(Int64(total)),
            unpricedCount: unpriced,
            pct: pct
        )
    }

    var body: some View {
        let isDark = colorScheme == .dark
        let increasedContrast = colorSchemeContrast == .increased
        let shape = RoundedRectangle(cornerRadius: HimalayaRadius.control, style: .continuous)
        let tone = viewModel.pricingBadgeTone
        let pillText = viewModel.pricingStatusPillText(l10n: l10n)
        let coverageText = coverageSummaryText()
        let isWarningTone = tone == .amber || tone == .red || viewModel.hasUnpricedRequests || viewModel.totalSkippedBusyDBs > 0
        let accentToneColor = dotColor(for: isWarningTone && tone == .green ? .amber : tone, isDark: isDark)
        let isActiveSurface = activePopover == .pricing || hoverPhase == .hovered

        let backgroundFill: Color = if isWarningTone {
            accentToneColor.opacity(isActiveSurface ? 0.16 : 0.10)
        } else if isActiveSurface {
            HimalayaColor.controlSurfaceHover(isDark)
        } else {
            HimalayaColor.segmentedTrack(isDark)
        }

        let borderColor: Color = if isWarningTone {
            accentToneColor.opacity(0.32)
        } else if isActiveSurface {
            HimalayaColor.borderControl(isDark, increasedContrast: increasedContrast)
        } else {
            HimalayaColor.borderSubtle(isDark, increasedContrast: increasedContrast)
        }

        Button {
            HimalayaHaptics.tap()
            activePopover = (activePopover == .pricing) ? .none : .pricing
        } label: {
            HStack(spacing: 6) {
                LeadingIndicatorSlot(
                    idleContent: .dot(color: accentToneColor, diameter: 6.5),
                    isLoading: viewModel.isRefreshingPrices,
                    isConfirmed: viewModel.isPricingRefreshConfirmed && !viewModel.isRefreshingPrices,
                    checkmarkSize: 10.5,
                    checkmarkColor: HimalayaColor.statusGreen(isDark),
                    spinnerTint: HimalayaColor.textSecondary(isDark),
                    trailingSpacing: 0
                )

                Text(verbatim: pillText)
                    .font(.system(size: 11.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(
                        isWarningTone
                            ? accentToneColor
                            : HimalayaColor.textSecondary(isDark)
                    )
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, 10)
            .frame(height: HimalayaControlHeight.standard)
            .background(backgroundFill, in: shape)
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
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isActiveSurface)
        .help(l10n.usagePricingStatusPillHelp)
        .accessibilityLabel(l10n.usagePricingStatusAccessibility(badge: pillText, coverage: coverageText))
        .onHover { hovering in
            hoverPhase = hovering ? .hovered : .idle
        }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
        .popover(isPresented: $activePopover.isPricingPresented, arrowEdge: .bottom) {
            UsagePricingChainPopoverCard(
                viewModel: viewModel,
                coverageSummary: coverageText,
                l10n: l10n
            )
        }
    }
}

private struct UsagePricingChainPopoverCard: View {
    let viewModel: UsageViewModel
    let coverageSummary: String
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme

    private func tierDotColor(
        status: PricingTierAttemptStatus,
        isBundledTier: Bool,
        retainedStaleRemoteCache: Bool,
        isDark: Bool
    ) -> Color {
        switch status {
        case .active:
            if isBundledTier || retainedStaleRemoteCache {
                return HimalayaColor.statusAmber(isDark)
            }
            return HimalayaColor.statusGreen(isDark)
        case .standby:
            return HimalayaColor.borderControl(isDark)
        case .failed:
            return HimalayaColor.statusRed(isDark)
        }
    }

    private func lastUpdatedSummary() -> String {
        guard let refreshedAt = viewModel.lastPricingRefreshedAt else {
            return l10n.usagePricingNeverUpdated
        }
        let delta = max(0, viewModel.effectiveReferenceDate.timeIntervalSince(refreshedAt))
        let age: String
        if delta < 60 {
            age = l10n.usageAgeJustNow
        } else if delta < 3_600 {
            age = "\(Int(delta / 60))m"
        } else if delta < 86_400 {
            age = "\(Int(delta / 3_600))h"
        } else {
            age = "\(Int(delta / 86_400))d"
        }
        let clock = UsageViewModel.formatShortClockTime(refreshedAt)
        return "\(l10n.usagePricingLastUpdatedValue(age)) · \(clock)"
    }

    var body: some View {
        let isDark = colorScheme == .dark
        let report = viewModel.pricingTierReport

        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(l10n.usagePricingPopoverTitle)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                Spacer(minLength: 8)
                Text(verbatim: coverageSummary)
                    .font(.system(size: 11, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(
                        viewModel.hasUnpricedRequests
                            ? HimalayaColor.statusAmber(isDark)
                            : HimalayaColor.textSecondary(isDark)
                    )
                    .lineLimit(1)
            }

            VStack(alignment: .leading, spacing: 6) {
                UsagePricingTierRowView(
                    tierName: l10n.usagePricingTierModelsDev,
                    statusText: l10n.usagePricingTierStatusText(
                        status: report.modelsDev,
                        isBundledTier: false,
                        retainedStaleRemoteCache: report.retainedStaleRemoteCache
                    ),
                    dotColor: tierDotColor(
                        status: report.modelsDev,
                        isBundledTier: false,
                        retainedStaleRemoteCache: report.retainedStaleRemoteCache,
                        isDark: isDark
                    ),
                    isFailed: report.modelsDev.failureKind != nil,
                    isDark: isDark
                )
                UsagePricingTierRowView(
                    tierName: l10n.usagePricingTierLiteLLM,
                    statusText: l10n.usagePricingTierStatusText(
                        status: report.liteLLM,
                        isBundledTier: false,
                        retainedStaleRemoteCache: report.retainedStaleRemoteCache
                    ),
                    dotColor: tierDotColor(
                        status: report.liteLLM,
                        isBundledTier: false,
                        retainedStaleRemoteCache: report.retainedStaleRemoteCache,
                        isDark: isDark
                    ),
                    isFailed: report.liteLLM.failureKind != nil,
                    isDark: isDark
                )
                UsagePricingTierRowView(
                    tierName: l10n.usagePricingTierBundledSnapshot,
                    statusText: l10n.usagePricingTierStatusText(
                        status: report.bundledSnapshot,
                        isBundledTier: true,
                        retainedStaleRemoteCache: report.retainedStaleRemoteCache
                    ),
                    dotColor: tierDotColor(
                        status: report.bundledSnapshot,
                        isBundledTier: true,
                        retainedStaleRemoteCache: report.retainedStaleRemoteCache,
                        isDark: isDark
                    ),
                    isFailed: report.bundledSnapshot.failureKind != nil,
                    isDark: isDark
                )
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(l10n.usagePricingLastUpdatedLabel)
                        .font(.system(size: 11, weight: .regular))
                        .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    Spacer(minLength: 6)
                    Text(verbatim: lastUpdatedSummary())
                        .font(.system(size: 11, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                        .lineLimit(1)
                }
            }

            // C2: Honest busy WAL database telemetry notices (never fabricated)
            if viewModel.skippedBusyDatabases > 0 || viewModel.skippedBusySummaryDBs > 0 {
                VStack(alignment: .leading, spacing: 4) {
                    if viewModel.skippedBusyDatabases > 0 {
                        UsagePricingWarningStrip(
                            text: l10n.usageWalSkippedSessionDBs(viewModel.skippedBusyDatabases),
                            isDark: isDark
                        )
                    }
                    if viewModel.skippedBusySummaryDBs > 0 {
                        UsagePricingWarningStrip(
                            text: l10n.usageWalSkippedSummaryDBs(viewModel.skippedBusySummaryDBs),
                            isDark: isDark
                        )
                    }
                }
            }

            UsageHeaderCancelableButton(
                idleLabel: l10n.usageRefreshPricing,
                idleSymbol: "arrow.triangle.2.circlepath",
                cancelLabel: l10n.usageCancelPricingRefresh,
                confirmedLabel: l10n.usagePricingConfirmedShort,
                helpText: viewModel.isRefreshingPrices ? l10n.usageCancelPricingRefresh : l10n.usageRefreshPricing,
                isRunning: viewModel.isRefreshingPrices,
                isConfirmed: viewModel.isPricingRefreshConfirmed,
                expandFullWidth: true,
                onTrigger: { viewModel.manualRefreshPrices() },
                onCancel: { viewModel.cancelActivePricingRefresh() }
            )
        }
        .padding(14)
        .frame(width: 304)
    }
}

private struct UsagePricingTierRowView: View {
    let tierName: String
    let statusText: String
    let dotColor: Color
    let isFailed: Bool
    let isDark: Bool

    nonisolated init(
        tierName: String,
        statusText: String,
        dotColor: Color,
        isFailed: Bool,
        isDark: Bool
    ) {
        self.tierName = tierName
        self.statusText = statusText
        self.dotColor = dotColor
        self.isFailed = isFailed
        self.isDark = isDark
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)

        HStack(spacing: 8) {
            Circle()
                .fill(dotColor)
                .frame(width: 6.5, height: 6.5)

            Text(verbatim: tierName)
                .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                .foregroundStyle(HimalayaColor.textPrimary(isDark))
                .lineLimit(1)

            Spacer(minLength: 8)

            Text(verbatim: statusText)
                .font(.system(size: 11, weight: isFailed ? .medium : .regular))
                .foregroundStyle(
                    isFailed
                        ? HimalayaColor.statusRed(isDark)
                        : HimalayaColor.textSecondary(isDark)
                )
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(HimalayaColor.segmentedTrack(isDark), in: shape)
    }
}

private struct UsagePricingWarningStrip: View {
    let text: String
    let isDark: Bool

    var body: some View {
        let amber = HimalayaColor.statusAmber(isDark)
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)

        HStack(alignment: .top, spacing: 6) {
            HimalayaIcon("exclamationmark.triangle", size: 11)
                .foregroundStyle(amber)
                .padding(.top, 1)
                .accessibilityHidden(true)

            Text(verbatim: text)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(amber)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(amber.opacity(0.11), in: shape)
        .overlay(shape.strokeBorder(amber.opacity(0.28), lineWidth: 1))
    }
}

// MARK: - Scan / Cancel Button & Export Menu & Methodology Help

internal struct UsageHeaderScanActionButton: View {
    let viewModel: UsageViewModel
    let l10n: L10n

    var body: some View {
        UsageHeaderCancelableButton(
            idleLabel: l10n.usageScanAction,
            idleSymbol: "arrow.clockwise",
            cancelLabel: l10n.usageCancelScanShort,
            confirmedLabel: l10n.usageScanConfirmedShort,
            helpText: viewModel.isScanning ? l10n.usageCancelScan : l10n.usageScanHelp,
            isRunning: viewModel.isScanning,
            isConfirmed: viewModel.isScanConfirmed,
            expandFullWidth: false,
            onTrigger: { viewModel.manualRescan() },
            onCancel: { viewModel.cancelActiveScan() }
        )
        .fixedSize(horizontal: true, vertical: false)
    }
}

internal struct UsageHeaderExportMenuItems: View {
    let viewModel: UsageViewModel
    let l10n: L10n

    var body: some View {
        let reqCount = UsageViewModel.formatExactInteger(Int64(viewModel.heroMetrics.totalRequests))
        let sessionCount = UsageViewModel.formatExactInteger(Int64(viewModel.heroMetrics.sessionCount))
        let isExporting = viewModel.isExporting

        Button(l10n.usageExportRequestsCSVWithCount(reqCount)) {
            viewModel.promptAndExportUsageData(scope: .requests, format: .csv, l10n: l10n)
        }
        .disabled(isExporting)

        Button(l10n.usageExportSessionsCSVWithCount(sessionCount)) {
            viewModel.promptAndExportUsageData(scope: .sessions, format: .csv, l10n: l10n)
        }
        .disabled(isExporting)

        Button(l10n.usageExportSnapshotJSON) {
            viewModel.promptAndExportUsageData(scope: .summary, format: .json, l10n: l10n)
        }
        .disabled(isExporting)
    }
}

internal struct UsageHeaderExportMenuButton: View {
    let viewModel: UsageViewModel
    let l10n: L10n

    var body: some View {
        HimalayaIconMenuButton(
            systemImage: "square.and.arrow.up",
            helpText: l10n.usageExportMenuHelp,
            isDisabled: viewModel.isExporting
        ) {
            UsageHeaderExportMenuItems(viewModel: viewModel, l10n: l10n)
        }
    }
}

internal struct UsageHeaderMethodologyHelpTrigger: View {
    let l10n: L10n

    @Environment(\.himalayaTheme) private var theme

    var body: some View {
        HimalayaHelpPopoverTrigger(
            accessibilityLabel: l10n.usageMethodologyTitle,
            helpText: l10n.usageMethodologyButtonHelp,
            arrowEdge: .bottom,
            preferDarkPopover: true
        ) {
            UsageHeaderMethodologyCard(l10n: l10n, accent: theme.accent)
        }
    }
}

private struct UsageHeaderMethodologyCard: View {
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
                UsageHeaderMethodologyItem(
                    title: l10n.usageMethodologyDecodeTitle,
                    detail: l10n.usageMethodologyDecodeDetail
                )
                UsageHeaderMethodologyItem(
                    title: l10n.usageMethodologyTTFTTitle,
                    detail: l10n.usageMethodologyTTFTDetail
                )
                UsageHeaderMethodologyItem(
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

private struct UsageHeaderMethodologyItem: View {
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

// MARK: - Width-Locked 0px-Shift Cancelable Button (Single 150ms Gate + 900ms Hitstop Confirmation)

internal struct UsageHeaderCancelableButton: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let idleLabel: String
    let idleSymbol: String
    let cancelLabel: String
    let confirmedLabel: String
    let helpText: String
    let isRunning: Bool
    let isConfirmed: Bool
    let expandFullWidth: Bool
    let onTrigger: @MainActor () -> Void
    let onCancel: @MainActor () -> Void

    @State private var revealPhase: ProbingRevealPhase = .hidden
    @State private var sessionCounter: UInt64 = 0
    @State private var hoverPhase: UsageHeaderHoverPhase = .idle
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    var body: some View {
        let isDark = colorScheme == .dark
        let increasedContrast = colorSchemeContrast == .increased
        let shape = RoundedRectangle(cornerRadius: HimalayaRadius.control, style: .continuous)
        let green = HimalayaColor.statusGreen(isDark)
        let showCancel = isRunning && revealPhase.isRevealed(for: sessionCounter)
        let effectiveConfirmed = isConfirmed && !isRunning && !showCancel

        let activeLabel: String = if showCancel {
            cancelLabel
        } else if effectiveConfirmed {
            confirmedLabel
        } else {
            idleLabel
        }

        Button(action: handleTap) {
            HStack(spacing: 0) {
                LeadingIndicatorSlot(
                    idleContent: .symbol(
                        name: showCancel ? "xmark" : idleSymbol,
                        size: 12,
                        color: HimalayaColor.textSecondary(isDark)
                    ),
                    isLoading: isRunning,
                    isConfirmed: effectiveConfirmed,
                    checkmarkSize: 12,
                    checkmarkColor: green,
                    spinnerTint: HimalayaColor.textSecondary(isDark),
                    trailingSpacing: 6
                )

                ZStack {
                    Text(idleLabel)
                        .font(.system(size: 12.5, weight: .medium))
                        .fixedSize(horizontal: true, vertical: false)
                        .hidden()
                    Text(cancelLabel)
                        .font(.system(size: 12.5, weight: .medium))
                        .fixedSize(horizontal: true, vertical: false)
                        .hidden()
                    Text(confirmedLabel)
                        .font(.system(size: 12.5, weight: .medium))
                        .fixedSize(horizontal: true, vertical: false)
                        .hidden()
                    Text(activeLabel)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(
                            effectiveConfirmed
                                ? green
                                : HimalayaColor.textPrimary(isDark)
                        )
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            .padding(.horizontal, 11)
            .frame(maxWidth: expandFullWidth ? .infinity : nil)
            .frame(height: HimalayaControlHeight.standard)
            .background(
                hoverPhase == .hovered
                    ? HimalayaColor.controlSurfaceHover(isDark)
                    : HimalayaColor.controlSurface(isDark),
                in: shape
            )
            .overlay(
                ZStack {
                    shape.strokeBorder(
                        effectiveConfirmed
                            ? green.opacity(0.65)
                            : HimalayaColor.borderControl(isDark, increasedContrast: increasedContrast),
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
        .accessibilityLabel(activeLabel)
        .help(helpText)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: hoverPhase)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: effectiveConfirmed)
        .onHover { hovering in
            hoverPhase = hovering ? .hovered : .idle
        }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
        .task(id: isRunning) {
            await updateRevealPhase(running: isRunning)
        }
    }

    private func updateRevealPhase(running: Bool) async {
        guard running else {
            revealPhase = .hidden
            return
        }
        sessionCounter &+= 1
        if sessionCounter == 0 {
            sessionCounter = 1
        }
        let expectedSession = sessionCounter
        revealPhase = .waiting(taskID: expectedSession)
        do {
            try await Task.sleep(for: .milliseconds(150))
        } catch {
            return
        }
        if !Task.isCancelled && isRunning && sessionCounter == expectedSession {
            revealPhase = .revealed(taskID: expectedSession)
        }
    }

    private func handleTap() {
        HimalayaHaptics.tap()
        if isRunning {
            onCancel()
        } else {
            onTrigger()
        }
    }
}

// MARK: - Quiet Direct Time-Range Strip + Pessimistic Custom Date Popover + Active Scope Chips

internal struct UsageQuietTimeRangeStrip: View {
    let viewModel: UsageViewModel
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var activePopover: UsageHeaderPopover = .none
    @State private var barLayout: UsageControlBarLayoutMachine = .unmeasured
    @State private var narrowLayout: UsageHeroGridLayoutMachine = .unmeasured

    private var customRangeButtonTitle: String {
        if let custom = viewModel.customDateRange {
            let shortStart = custom.startDay.count >= 10 ? String(custom.startDay.dropFirst(5)) : custom.startDay
            let shortEnd = custom.endDay.count >= 10 ? String(custom.endDay.dropFirst(5)) : custom.endDay
            return custom.startDay == custom.endDay ? shortStart : "\(shortStart)–\(shortEnd)"
        }
        return l10n.usageRangeCustom
    }

    var body: some View {
        let isDark = colorScheme == .dark
        let selectedPreset = viewModel.selectedPresetSelection
        let isCustomActive = viewModel.customDateRange != nil
        let isCompactChips = barLayout.isTwoRows
        let isWrappedRange = narrowLayout.isTwoByTwo
        let chips = viewModel.activeScopeChips(l10n: l10n)
        let chipPadding: CGFloat = isCompactChips ? 6 : 9

        let customTriggerButton = UsageCustomRangeTriggerButton(
            title: customRangeButtonTitle,
            isSelected: isCustomActive || activePopover == .customDate,
            horizontalPadding: chipPadding,
            accent: theme.accent,
            isDark: isDark,
            helpText: l10n.usageCustomDatePopoverTitle,
            action: {
                if activePopover == .customDate {
                    viewModel.cancelCustomDateDraft()
                    activePopover = .none
                } else {
                    viewModel.openCustomDateDraft()
                    activePopover = .customDate
                }
            }
        )
        .popover(isPresented: $activePopover.isCustomDatePresented, arrowEdge: .bottom) {
            UsageCustomDatePopoverCard(viewModel: viewModel, l10n: l10n)
        }

        VStack(alignment: .leading, spacing: 6) {
            if isWrappedRange {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 4) {
                        UsageQuietPresetButton(
                            title: l10n.usageRangePresetLabel(.today),
                            isSelected: selectedPreset == .today,
                            horizontalPadding: chipPadding,
                            isDark: isDark,
                            action: { viewModel.selectPresetRange(.today) }
                        )
                        UsageQuietPresetButton(
                            title: l10n.usageRangePresetLabel(.last24h),
                            isSelected: selectedPreset == .last24h,
                            horizontalPadding: chipPadding,
                            isDark: isDark,
                            action: { viewModel.selectPresetRange(.last24h) }
                        )
                        UsageQuietPresetButton(
                            title: l10n.usageRangePresetLabel(.days7),
                            isSelected: selectedPreset == .days7,
                            horizontalPadding: chipPadding,
                            isDark: isDark,
                            action: { viewModel.selectPresetRange(.days7) }
                        )
                        UsageQuietPresetButton(
                            title: l10n.usageRangePresetLabel(.days14),
                            isSelected: selectedPreset == .days14,
                            horizontalPadding: chipPadding,
                            isDark: isDark,
                            action: { viewModel.selectPresetRange(.days14) }
                        )
                        UsageQuietPresetButton(
                            title: l10n.usageRangePresetLabel(.days30),
                            isSelected: selectedPreset == .days30,
                            horizontalPadding: chipPadding,
                            isDark: isDark,
                            action: { viewModel.selectPresetRange(.days30) }
                        )
                        Spacer(minLength: 0)
                    }

                    HStack(spacing: 4) {
                        UsageQuietPresetButton(
                            title: l10n.usageRangePresetLabel(.all),
                            isSelected: selectedPreset == .all,
                            horizontalPadding: chipPadding,
                            isDark: isDark,
                            action: { viewModel.selectPresetRange(.all) }
                        )
                        customTriggerButton
                        Spacer(minLength: 0)
                    }
                }
            } else {
                HStack(spacing: 4) {
                    UsageQuietPresetButton(
                        title: l10n.usageRangePresetLabel(.today),
                        isSelected: selectedPreset == .today,
                        horizontalPadding: chipPadding,
                        isDark: isDark,
                        action: { viewModel.selectPresetRange(.today) }
                    )
                    UsageQuietPresetButton(
                        title: l10n.usageRangePresetLabel(.last24h),
                        isSelected: selectedPreset == .last24h,
                        horizontalPadding: chipPadding,
                        isDark: isDark,
                        action: { viewModel.selectPresetRange(.last24h) }
                    )
                    UsageQuietPresetButton(
                        title: l10n.usageRangePresetLabel(.days7),
                        isSelected: selectedPreset == .days7,
                        horizontalPadding: chipPadding,
                        isDark: isDark,
                        action: { viewModel.selectPresetRange(.days7) }
                    )
                    UsageQuietPresetButton(
                        title: l10n.usageRangePresetLabel(.days14),
                        isSelected: selectedPreset == .days14,
                        horizontalPadding: chipPadding,
                        isDark: isDark,
                        action: { viewModel.selectPresetRange(.days14) }
                    )
                    UsageQuietPresetButton(
                        title: l10n.usageRangePresetLabel(.days30),
                        isSelected: selectedPreset == .days30,
                        horizontalPadding: chipPadding,
                        isDark: isDark,
                        action: { viewModel.selectPresetRange(.days30) }
                    )
                    UsageQuietPresetButton(
                        title: l10n.usageRangePresetLabel(.all),
                        isSelected: selectedPreset == .all,
                        horizontalPadding: chipPadding,
                        isDark: isDark,
                        action: { viewModel.selectPresetRange(.all) }
                    )

                    customTriggerButton

                    Spacer(minLength: 0)
                }
            }

            if !chips.isEmpty {
                UsageActiveScopeChipsStrip(
                    chips: chips,
                    l10n: l10n,
                    accent: theme.accent,
                    isDark: isDark,
                    onRemove: { kind in
                        viewModel.removeScopeChip(kind)
                    },
                    onClearAll: {
                        viewModel.resetAllFilters()
                    }
                )
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: chips.count)
        .background(
            Color.clear
                .onGeometryChange(for: CGFloat.self) { proxy in
                    proxy.size.width
                } action: { width in
                    guard width > 0 else { return }
                    let next = UsageControlBarLayoutMachine.next(from: barLayout, width: Double(width))
                    if barLayout != next {
                        barLayout = next
                    }
                    let nextNarrow = UsageHeroGridLayoutMachine.next(from: narrowLayout, width: Double(width))
                    if narrowLayout != nextNarrow {
                        narrowLayout = nextNarrow
                    }
                }
        )
        .onChange(of: viewModel.customDateDraft) { _, newDraft in
            if !newDraft.isOpen && activePopover == .customDate {
                activePopover = .none
            } else if newDraft.isOpen && activePopover != .customDate {
                activePopover = .customDate
            }
        }
        .onChange(of: activePopover) { _, newPopover in
            if newPopover != .customDate && viewModel.customDateDraft.isOpen {
                viewModel.cancelCustomDateDraft()
            }
        }
    }
}

private struct UsageQuietPresetButton: View {
    let title: String
    let isSelected: Bool
    let horizontalPadding: CGFloat
    let isDark: Bool
    let action: @MainActor () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hoverPhase: UsageHeaderHoverPhase = .idle
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        let bgColor: Color = if isSelected {
            HimalayaColor.selectedNeutral(isDark)
        } else if hoverPhase == .hovered {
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
                .monospacedDigit()
                .foregroundStyle(
                    isSelected
                        ? HimalayaColor.textPrimary(isDark)
                        : HimalayaColor.textSecondary(isDark)
                )
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, horizontalPadding)
                .frame(height: 26)
                .background(bgColor, in: shape)
                .overlay(HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused))
                .frame(minHeight: 32)
                .contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .focusEffectDisabled()
        .focused($isFocused)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isSelected)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .onHover { hovering in
            hoverPhase = hovering ? .hovered : .idle
        }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }
}

private struct UsageCustomRangeTriggerButton: View {
    let title: String
    let isSelected: Bool
    let horizontalPadding: CGFloat
    let accent: Color
    let isDark: Bool
    let helpText: String
    let action: @MainActor () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hoverPhase: UsageHeaderHoverPhase = .idle
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        let bgColor: Color = if isSelected {
            accent.opacity(0.12)
        } else if hoverPhase == .hovered {
            HimalayaColor.hoverNeutral(isDark)
        } else {
            Color.clear
        }

        Button {
            HimalayaHaptics.tap()
            action()
        } label: {
            HStack(spacing: 4) {
                Text(verbatim: title)
                    .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                    .monospacedDigit()
                    .foregroundStyle(isSelected ? accent : HimalayaColor.textSecondary(isDark))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)

                HimalayaIcon("chevron.down", size: 9)
                    .foregroundStyle(isSelected ? accent.opacity(0.85) : HimalayaColor.textTertiary(isDark))
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, horizontalPadding)
            .frame(height: 26)
            .background(bgColor, in: shape)
            .overlay(
                ZStack {
                    shape.strokeBorder(isSelected ? accent.opacity(0.30) : Color.clear, lineWidth: 1)
                    HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused)
                }
            )
            .frame(minHeight: 32)
            .contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .focusEffectDisabled()
        .focused($isFocused)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isSelected)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .help(helpText)
        .onHover { hovering in
            hoverPhase = hovering ? .hovered : .idle
        }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }
}

// MARK: - Pessimistic Custom Date Popover Card (Strictly Bound to `UsageCustomDateDraftMachine`)

private struct UsageCustomDatePopoverCard: View {
    let viewModel: UsageViewModel
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    @State private var startDayInput: String = ""
    @State private var endDayInput: String = ""

    private struct QuickDateOption: Identifiable, Sendable, Equatable {
        let id: String
        let title: String
        let startDay: String
        let endDay: String
    }

    private func quickDateOptions() -> [QuickDateOption] {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: viewModel.effectiveReferenceDate)
        let todayKey = Self.formatDayKey(today, calendar: calendar)

        let yesterday = calendar.date(byAdding: .day, value: -1, to: today) ?? today
        let yesterdayKey = Self.formatDayKey(yesterday, calendar: calendar)

        let threeDaysAgo = calendar.date(byAdding: .day, value: -2, to: today) ?? today
        let threeDaysAgoKey = Self.formatDayKey(threeDaysAgo, calendar: calendar)

        // Last 7 days ending yesterday
        let lastWeekStart = calendar.date(byAdding: .day, value: -7, to: today) ?? yesterday
        let lastWeekStartKey = Self.formatDayKey(lastWeekStart, calendar: calendar)

        // First day of current month through today
        let thisMonthComps = calendar.dateComponents([.year, .month], from: today)
        let thisMonthStart = calendar.date(from: thisMonthComps) ?? today
        let thisMonthStartKey = Self.formatDayKey(thisMonthStart, calendar: calendar)

        // Previous full calendar month
        let lastMonthEnd = calendar.date(byAdding: .day, value: -1, to: thisMonthStart) ?? yesterday
        let lastMonthComps = calendar.dateComponents([.year, .month], from: lastMonthEnd)
        let lastMonthStart = calendar.date(from: lastMonthComps) ?? lastMonthEnd
        let lastMonthStartKey = Self.formatDayKey(lastMonthStart, calendar: calendar)
        let lastMonthEndKey = Self.formatDayKey(lastMonthEnd, calendar: calendar)

        return [
            QuickDateOption(id: "yesterday", title: l10n.usageCustomDateQuickYesterday, startDay: yesterdayKey, endDay: yesterdayKey),
            QuickDateOption(id: "last3d", title: l10n.usageCustomDateQuickLast3Days, startDay: threeDaysAgoKey, endDay: todayKey),
            QuickDateOption(id: "lastWeek", title: l10n.usageCustomDateQuickLastWeek, startDay: lastWeekStartKey, endDay: yesterdayKey),
            QuickDateOption(id: "thisMonth", title: l10n.usageCustomDateQuickThisMonth, startDay: thisMonthStartKey, endDay: todayKey),
            QuickDateOption(id: "lastMonth", title: l10n.usageCustomDateQuickLastMonth, startDay: lastMonthStartKey, endDay: lastMonthEndKey)
        ]
    }

    private static func formatDayKey(_ date: Date, calendar: Calendar) -> String {
        let comps = calendar.dateComponents([.year, .month, .day], from: date)
        let y = max(0, min(9999, comps.year ?? 1970))
        let m = max(1, min(12, comps.month ?? 1))
        let d = max(1, min(31, comps.day ?? 1))
        let yStr = y >= 1000 ? "\(y)" : (y >= 100 ? "0\(y)" : (y >= 10 ? "00\(y)" : "000\(y)"))
        let mStr = m >= 10 ? "\(m)" : "0\(m)"
        let dStr = d >= 10 ? "\(d)" : "0\(d)"
        return "\(yStr)-\(mStr)-\(dStr)"
    }

    var body: some View {
        let isDark = colorScheme == .dark
        let increasedContrast = colorSchemeContrast == .increased
        let draft = viewModel.customDateDraft
        let validationMessage: String? = draft.validation.flatMap { l10n.usageCustomDateValidationMessage($0) }
        let inputShape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        let options = quickDateOptions()
        let onSelectQuick: @MainActor @Sendable (String, String) -> Void = { start, end in
            HimalayaHaptics.snap()
            _ = viewModel.applyQuickCustomDateRange(startDay: start, endDay: end)
        }

        VStack(alignment: .leading, spacing: 14) {
            Text(l10n.usageCustomDatePopoverTitle)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(HimalayaColor.textPrimary(isDark))

            // Quick date range presets
            HStack(spacing: 6) {
                ForEach(options) { @Sendable option in
                    UsageQuickDateChipButton(
                        title: option.title,
                        startDay: option.startDay,
                        endDay: option.endDay,
                        isDark: isDark,
                        onSelect: onSelectQuick
                    )
                }
            }

            // Start / End civil date inputs (YYYY-MM-DD)
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(l10n.usageCustomDateStartLabel)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))

                    TextField(l10n.usageCustomDateFormatPlaceholder, text: $startDayInput)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                        .monospacedDigit()
                        .padding(.horizontal, 9)
                        .frame(height: HimalayaControlHeight.standard)
                        .background(HimalayaColor.inputSurface(isDark), in: inputShape)
                        .overlay(
                            inputShape.strokeBorder(
                                validationMessage != nil
                                    ? HimalayaColor.statusRed(isDark).opacity(0.65)
                                    : HimalayaColor.borderControl(isDark, increasedContrast: increasedContrast),
                                lineWidth: 1
                            )
                        )
                        .accessibilityLabel(l10n.usageCustomDateStartLabel)
                        .onSubmit {
                            if viewModel.customDateDraft.canCommit {
                                _ = viewModel.commitCustomDateDraft()
                            }
                        }
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text(l10n.usageCustomDateEndLabel)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))

                    TextField(l10n.usageCustomDateFormatPlaceholder, text: $endDayInput)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                        .monospacedDigit()
                        .padding(.horizontal, 9)
                        .frame(height: HimalayaControlHeight.standard)
                        .background(HimalayaColor.inputSurface(isDark), in: inputShape)
                        .overlay(
                            inputShape.strokeBorder(
                                validationMessage != nil
                                    ? HimalayaColor.statusRed(isDark).opacity(0.65)
                                    : HimalayaColor.borderControl(isDark, increasedContrast: increasedContrast),
                                lineWidth: 1
                            )
                        )
                        .accessibilityLabel(l10n.usageCustomDateEndLabel)
                        .onSubmit {
                            if viewModel.customDateDraft.canCommit {
                                _ = viewModel.commitCustomDateDraft()
                            }
                        }
                }
            }

            // Pessimistic validation error feedback (never allows invalid range commit)
            if let validationMessage {
                HStack(spacing: 6) {
                    HimalayaIcon("exclamationmark.circle", size: 11.5)
                        .foregroundStyle(HimalayaColor.statusRed(isDark))
                        .accessibilityHidden(true)
                    Text(verbatim: validationMessage)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(HimalayaColor.statusRed(isDark))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            HStack(spacing: 8) {
                Spacer(minLength: 0)

                HimalayaSecondaryButton(l10n.usageCustomDateCancel) {
                    viewModel.cancelCustomDateDraft()
                }

                HimalayaPrimaryButton(
                    l10n.usageCustomDateApply,
                    isDisabled: !draft.canCommit
                ) {
                    _ = viewModel.commitCustomDateDraft()
                }
            }
        }
        .padding(14)
        .frame(width: 344)
        .onAppear {
            startDayInput = viewModel.customDateDraft.startDay ?? ""
            endDayInput = viewModel.customDateDraft.endDay ?? ""
        }
        .onChange(of: startDayInput) { _, newValue in
            if viewModel.customDateDraft.startDay != newValue {
                viewModel.updateCustomDateStart(newValue)
            }
        }
        .onChange(of: endDayInput) { _, newValue in
            if viewModel.customDateDraft.endDay != newValue {
                viewModel.updateCustomDateEnd(newValue)
            }
        }
        .onChange(of: viewModel.customDateDraft) { _, newDraft in
            if let s = newDraft.startDay, s != startDayInput {
                startDayInput = s
            }
            if let e = newDraft.endDay, e != endDayInput {
                endDayInput = e
            }
        }
    }
}

private struct UsageQuickDateChipButton: View {
    let title: String
    let startDay: String
    let endDay: String
    let isDark: Bool
    let onSelect: @MainActor @Sendable (String, String) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hoverPhase: UsageHeaderHoverPhase = .idle
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    nonisolated init(
        title: String,
        startDay: String,
        endDay: String,
        isDark: Bool,
        onSelect: @escaping @MainActor @Sendable (String, String) -> Void
    ) {
        self.title = title
        self.startDay = startDay
        self.endDay = endDay
        self.isDark = isDark
        self.onSelect = onSelect
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)

        Button {
            onSelect(startDay, endDay)
        } label: {
            Text(verbatim: title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(
                    hoverPhase == .hovered
                        ? HimalayaColor.textPrimary(isDark)
                        : HimalayaColor.textSecondary(isDark)
                )
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 7)
                .frame(height: 24)
                .background(
                    hoverPhase == .hovered
                        ? HimalayaColor.hoverNeutral(isDark)
                        : HimalayaColor.segmentedTrack(isDark),
                    in: shape
                )
                .overlay(HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused))
                .frame(minHeight: 28)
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

// MARK: - Active Scope Filter Chips Strip (Visible, One-Click `×`, Clear All)

private struct UsageActiveScopeChipsStrip: View {
    let chips: [UsageScopeFilterChipSnapshot]
    let l10n: L10n
    let accent: Color
    let isDark: Bool
    let onRemove: @MainActor @Sendable (UsageScopeFilterChipKind) -> Void
    let onClearAll: @MainActor () -> Void

    var body: some View {
        let currentL10n = l10n

        HimalayaScrollView(.horizontal, indicators: .hidden) {
            HStack(spacing: 6) {
                ForEach(chips) { @Sendable chip in
                    UsageScopeChipView(
                        chip: chip,
                        removeHelp: currentL10n.usageScopeChipRemoveHelp(chip.label),
                        accent: accent,
                        isDark: isDark,
                        onRemove: onRemove
                    )
                }

                UsageClearAllFiltersButton(
                    title: l10n.usageClearAllFilters,
                    helpText: l10n.usageClearAllFiltersHelp,
                    isDark: isDark,
                    action: onClearAll
                )
            }
            .padding(.vertical, 1)
        }
    }
}

private struct UsageScopeChipView: View {
    let chip: UsageScopeFilterChipSnapshot
    let removeHelp: String
    let accent: Color
    let isDark: Bool
    let onRemove: @MainActor @Sendable (UsageScopeFilterChipKind) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hoverPhase: UsageHeaderHoverPhase = .idle
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    nonisolated init(
        chip: UsageScopeFilterChipSnapshot,
        removeHelp: String,
        accent: Color,
        isDark: Bool,
        onRemove: @escaping @MainActor @Sendable (UsageScopeFilterChipKind) -> Void
    ) {
        self.chip = chip
        self.removeHelp = removeHelp
        self.accent = accent
        self.isDark = isDark
        self.onRemove = onRemove
    }

    var body: some View {
        let shape = Capsule(style: .continuous)

        Button {
            HimalayaHaptics.tap()
            onRemove(chip.kind)
        } label: {
            HStack(spacing: 5) {
                Text(verbatim: chip.label)
                    .font(.system(size: 11, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(accent)
                    .lineLimit(1)

                HimalayaIcon("xmark", size: 8.5)
                    .foregroundStyle(accent.opacity(hoverPhase == .hovered ? 1.0 : 0.72))
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 9)
            .frame(height: HimalayaControlHeight.badge)
            .background(accent.opacity(hoverPhase == .hovered ? 0.16 : 0.10), in: shape)
            .overlay(
                ZStack {
                    shape.strokeBorder(accent.opacity(0.28), lineWidth: 1)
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
        .help(removeHelp)
        .accessibilityLabel(removeHelp)
        .onHover { hovering in
            hoverPhase = hovering ? .hovered : .idle
        }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }
}

private struct UsageClearAllFiltersButton: View {
    let title: String
    let helpText: String
    let isDark: Bool
    let action: @MainActor () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hoverPhase: UsageHeaderHoverPhase = .idle
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    var body: some View {
        let shape = Capsule(style: .continuous)

        Button {
            HimalayaHaptics.tap()
            action()
        } label: {
            Text(verbatim: title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(
                    hoverPhase == .hovered
                        ? HimalayaColor.textPrimary(isDark)
                        : HimalayaColor.textTertiary(isDark)
                )
                .lineLimit(1)
                .padding(.horizontal, 8)
                .frame(height: HimalayaControlHeight.badge)
                .background(
                    hoverPhase == .hovered ? HimalayaColor.hoverNeutral(isDark) : Color.clear,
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
        .help(helpText)
        .accessibilityLabel(helpText)
        .onHover { hovering in
            hoverPhase = hovering ? .hovered : .idle
        }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }
}

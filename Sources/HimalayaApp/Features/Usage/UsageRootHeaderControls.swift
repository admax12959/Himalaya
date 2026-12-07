import Foundation
import HimalayaCore
import HimalayaDesign
import HimalayaInfra
import SwiftUI

// MARK: - Explicit Header Popover Enum (Zero Loose Booleans)

internal enum UsageHeaderPopover: Equatable, Sendable {
    case none, pricing, customDate

    var isPricingPresented: Bool {
        get { self == .pricing }
        set { self = newValue ? .pricing : (self == .pricing ? .none : self) }
    }

    var isCustomDatePresented: Bool {
        get { self == .customDate }
        set { self = newValue ? .customDate : (self == .customDate ? .none : self) }
    }
}

// MARK: - Center Slot: Single-Row 0px-CLS Segmented Tab Switcher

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

// MARK: - Pricing Chain Status Pill + C1/C2 Honest 3-Tier Popover

internal struct UsagePricingStatusPopoverTrigger: View {
    let viewModel: UsageViewModel
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var activePopover: UsageHeaderPopover = .none
    @State private var hoverPhase: UsageHoverPhase = .idle
    @State private var focusPhase: UsageFocusPhase = .idle
    @FocusState private var isFocused: Bool

    private func dotColor(for tone: StatusDotTone, isDark: Bool) -> Color {
        switch tone {
        case .green: HimalayaColor.statusGreen(isDark)
        case .amber: HimalayaColor.statusAmber(isDark)
        case .red: HimalayaColor.statusRed(isDark)
        case .neutral: HimalayaColor.textTertiary(isDark)
        }
    }

    private func coverageSummaryText() -> String {
        let total = viewModel.heroMetrics.totalRequests
        guard total > 0 else { return l10n.usagePricingCoverageEmpty }
        let priced = viewModel.pricedRequestCount
        return l10n.usagePricingCoverageSummary(
            priced: UsageViewModel.formatExactInteger(Int64(priced)),
            total: UsageViewModel.formatExactInteger(Int64(total)),
            unpricedCount: viewModel.unpricedRequestCount,
            pct: UsageViewModel.formatWholePercent(Double(priced) / Double(total))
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
        let accentToneColor = dotColor(for: (isWarningTone && tone == .green) ? .amber : tone, isDark: isDark)
        let isActiveSurface = activePopover == .pricing || hoverPhase.isHovered

        let backgroundFill: Color = isWarningTone
            ? accentToneColor.opacity(isActiveSurface ? 0.16 : 0.10)
            : (isActiveSurface ? HimalayaColor.controlSurfaceHover(isDark) : HimalayaColor.segmentedTrack(isDark))
        let borderColor: Color = isWarningTone
            ? accentToneColor.opacity(0.32)
            : (isActiveSurface
                ? HimalayaColor.borderControl(isDark, increasedContrast: increasedContrast)
                : HimalayaColor.borderSubtle(isDark, increasedContrast: increasedContrast))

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
                    .font(.system(size: 11.5, weight: .medium)).monospacedDigit()
                    .foregroundStyle(isWarningTone ? accentToneColor : HimalayaColor.textSecondary(isDark))
                    .lineLimit(1).fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, 10)
            .frame(height: HimalayaControlHeight.standard)
            .background(backgroundFill, in: shape)
            .overlay(
                ZStack {
                    shape.strokeBorder(borderColor, lineWidth: 1)
                    HimalayaFocusRing(shape: shape, isVisible: focusPhase.isKeyboard)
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
        .onHover { hoverPhase = $0 ? .hovered : .idle }
        .onChange(of: isFocused) { _, focused in
            focusPhase = (focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()) ? .keyboard : .idle
        }
        .popover(isPresented: $activePopover.isPricingPresented, arrowEdge: .bottom) {
            UsagePricingChainPopoverCard(viewModel: viewModel, coverageSummary: coverageText, l10n: l10n)
        }
    }
}

private struct UsagePricingChainPopoverCard: View {
    let viewModel: UsageViewModel
    let coverageSummary: String
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme

    private func tierDotColor(_ status: PricingTierAttemptStatus, isBundled: Bool, retainedStale: Bool, isDark: Bool) -> Color {
        switch status {
        case .active: (isBundled || retainedStale) ? HimalayaColor.statusAmber(isDark) : HimalayaColor.statusGreen(isDark)
        case .standby: HimalayaColor.borderControl(isDark)
        case .failed: HimalayaColor.statusRed(isDark)
        }
    }

    private func lastUpdatedSummary() -> String {
        guard let refreshedAt = viewModel.lastPricingRefreshedAt else { return l10n.usagePricingNeverUpdated }
        let delta = max(0, viewModel.effectiveReferenceDate.timeIntervalSince(refreshedAt))
        let age: String = delta < 60 ? l10n.usageAgeJustNow
            : (delta < 3_600 ? "\(Int(delta / 60))m" : (delta < 86_400 ? "\(Int(delta / 3_600))h" : "\(Int(delta / 86_400))d"))
        return "\(l10n.usagePricingLastUpdatedValue(age)) · \(UsageViewModel.formatShortClockTime(refreshedAt))"
    }

    private func tierRow(_ name: String, status: PricingTierAttemptStatus, isBundled: Bool, stale: Bool, isDark: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        let isFailed = status.failureKind != nil
        return HStack(spacing: 8) {
            Circle().fill(tierDotColor(status, isBundled: isBundled, retainedStale: stale, isDark: isDark)).frame(width: 6.5, height: 6.5)
            Text(verbatim: name).font(.system(size: 11.5, weight: .medium, design: .monospaced))
                .foregroundStyle(HimalayaColor.textPrimary(isDark)).lineLimit(1)
            Spacer(minLength: 8)
            Text(verbatim: l10n.usagePricingTierStatusText(status: status, isBundledTier: isBundled, retainedStaleRemoteCache: stale))
                .font(.system(size: 11, weight: isFailed ? .medium : .regular))
                .foregroundStyle(isFailed ? HimalayaColor.statusRed(isDark) : HimalayaColor.textSecondary(isDark))
                .lineLimit(1).truncationMode(.tail)
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(HimalayaColor.segmentedTrack(isDark), in: shape)
    }

    private func warningStrip(_ text: String, isDark: Bool) -> some View {
        let amber = HimalayaColor.statusAmber(isDark)
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        return HStack(alignment: .top, spacing: 6) {
            HimalayaIcon("exclamationmark.triangle", size: 11).foregroundStyle(amber).padding(.top, 1).accessibilityHidden(true)
            Text(verbatim: text).font(.system(size: 11, weight: .medium)).foregroundStyle(amber).fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 9).padding(.vertical, 6).frame(maxWidth: .infinity, alignment: .leading)
        .background(amber.opacity(0.11), in: shape).overlay(shape.strokeBorder(amber.opacity(0.28), lineWidth: 1))
    }

    var body: some View {
        let isDark = colorScheme == .dark
        let report = viewModel.pricingTierReport
        let stale = report.retainedStaleRemoteCache

        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(l10n.usagePricingPopoverTitle).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(HimalayaColor.textPrimary(isDark))
                Spacer(minLength: 8)
                Text(verbatim: coverageSummary).font(.system(size: 11, weight: .medium)).monospacedDigit()
                    .foregroundStyle(viewModel.hasUnpricedRequests ? HimalayaColor.statusAmber(isDark) : HimalayaColor.textSecondary(isDark)).lineLimit(1)
            }

            VStack(alignment: .leading, spacing: 6) {
                tierRow(l10n.usagePricingTierModelsDev, status: report.modelsDev, isBundled: false, stale: stale, isDark: isDark)
                tierRow(l10n.usagePricingTierLiteLLM, status: report.liteLLM, isBundled: false, stale: stale, isDark: isDark)
                tierRow(l10n.usagePricingTierBundledSnapshot, status: report.bundledSnapshot, isBundled: true, stale: stale, isDark: isDark)
            }

            HStack(spacing: 6) {
                Text(l10n.usagePricingLastUpdatedLabel).font(.system(size: 11)).foregroundStyle(HimalayaColor.textTertiary(isDark))
                Spacer(minLength: 6)
                Text(verbatim: lastUpdatedSummary()).font(.system(size: 11, weight: .medium)).monospacedDigit()
                    .foregroundStyle(HimalayaColor.textSecondary(isDark)).lineLimit(1)
            }

            if viewModel.skippedBusyDatabases > 0 || viewModel.skippedBusySummaryDBs > 0 {
                VStack(alignment: .leading, spacing: 4) {
                    if viewModel.skippedBusyDatabases > 0 { warningStrip(l10n.usageWalSkippedSessionDBs(viewModel.skippedBusyDatabases), isDark: isDark) }
                    if viewModel.skippedBusySummaryDBs > 0 { warningStrip(l10n.usageWalSkippedSummaryDBs(viewModel.skippedBusySummaryDBs), isDark: isDark) }
                }
            }

            UsageHeaderCancelableButton(
                idleLabel: l10n.usageRefreshPricing, idleSymbol: "arrow.triangle.2.circlepath",
                cancelLabel: l10n.usageCancelPricingRefresh, confirmedLabel: l10n.usagePricingConfirmedShort,
                helpText: viewModel.isRefreshingPrices ? l10n.usageCancelPricingRefresh : l10n.usageRefreshPricing,
                isRunning: viewModel.isRefreshingPrices, isConfirmed: viewModel.isPricingRefreshConfirmed, expandFullWidth: true,
                onTrigger: { viewModel.manualRefreshPrices() },
                onCancel: { viewModel.cancelActivePricingRefresh() }
            )
        }
        .padding(14).frame(width: 304)
    }
}

// MARK: - Scan / Cancel Button, Export Menu & Methodology Help

internal struct UsageHeaderScanActionButton: View {
    let viewModel: UsageViewModel
    let l10n: L10n

    var body: some View {
        UsageHeaderCancelableButton(
            idleLabel: l10n.usageScanAction, idleSymbol: "arrow.clockwise",
            cancelLabel: l10n.usageCancelScanShort, confirmedLabel: l10n.usageScanConfirmedShort,
            helpText: viewModel.isScanning ? l10n.usageCancelScan : l10n.usageScanHelp,
            isRunning: viewModel.isScanning, isConfirmed: viewModel.isScanConfirmed, expandFullWidth: false,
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
        let disabled = viewModel.isExporting

        Button(l10n.usageExportRequestsCSVWithCount(reqCount)) {
            viewModel.promptAndExportUsageData(scope: .requests, format: .csv, l10n: l10n)
        }.disabled(disabled)
        Button(l10n.usageExportSessionsCSVWithCount(sessionCount)) {
            viewModel.promptAndExportUsageData(scope: .sessions, format: .csv, l10n: l10n)
        }.disabled(disabled)
        Button(l10n.usageExportSnapshotJSON) {
            viewModel.promptAndExportUsageData(scope: .summary, format: .json, l10n: l10n)
        }.disabled(disabled)
    }
}

internal struct UsageHeaderExportMenuButton: View {
    let viewModel: UsageViewModel
    let l10n: L10n

    var body: some View {
        HimalayaIconMenuButton(systemImage: "square.and.arrow.up", helpText: l10n.usageExportMenuHelp, isDisabled: viewModel.isExporting) {
            UsageHeaderExportMenuItems(viewModel: viewModel, l10n: l10n)
        }
    }
}

internal struct UsageHeaderMethodologyHelpTrigger: View {
    let l10n: L10n
    @Environment(\.himalayaTheme) private var theme

    var body: some View {
        HimalayaHelpPopoverTrigger(
            accessibilityLabel: l10n.usageMethodologyTitle, helpText: l10n.usageMethodologyButtonHelp,
            arrowEdge: .bottom, preferDarkPopover: true
        ) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Circle().fill(theme.accent).frame(width: 7, height: 7)
                    Text(l10n.usageMethodologyTitle).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(Color.white)
                }
                VStack(alignment: .leading, spacing: 8) {
                    methodologyItem(l10n.usageMethodologyDecodeTitle, l10n.usageMethodologyDecodeDetail)
                    methodologyItem(l10n.usageMethodologyTTFTTitle, l10n.usageMethodologyTTFTDetail)
                    methodologyItem(l10n.usageMethodologyCacheTitle, l10n.usageMethodologyCacheDetail)
                }
                Rectangle().fill(Color.white.opacity(0.10)).frame(height: 1)
                HStack(alignment: .top, spacing: 6) {
                    HimalayaIcon("lock.shield", size: 11).foregroundStyle(Color(red: 0.251, green: 0.788, blue: 0.518))
                        .padding(.top, 1).accessibilityHidden(true)
                    Text(l10n.usageMethodologyPrivacyDetail).font(.system(size: 11))
                        .foregroundStyle(Color.white.opacity(0.74)).fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(14).frame(width: 284).background(Color(red: 0.085, green: 0.095, blue: 0.120)).preferredColorScheme(.dark)
        }
    }

    private func methodologyItem(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(Color.white.opacity(0.92))
            Text(detail).font(.system(size: 11)).foregroundStyle(Color.white.opacity(0.70)).fixedSize(horizontal: false, vertical: true)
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
    @State private var hoverPhase: UsageHoverPhase = .idle
    @State private var focusPhase: UsageFocusPhase = .idle
    @FocusState private var isFocused: Bool

    var body: some View {
        let isDark = colorScheme == .dark
        let increasedContrast = colorSchemeContrast == .increased
        let shape = RoundedRectangle(cornerRadius: HimalayaRadius.control, style: .continuous)
        let green = HimalayaColor.statusGreen(isDark)
        let showCancel = isRunning && revealPhase.isRevealed(for: sessionCounter)
        let effectiveConfirmed = isConfirmed && !isRunning && !showCancel
        let activeLabel = showCancel ? cancelLabel : (effectiveConfirmed ? confirmedLabel : idleLabel)

        Button {
            HimalayaHaptics.tap()
            if isRunning { onCancel() } else { onTrigger() }
        } label: {
            HStack(spacing: 0) {
                LeadingIndicatorSlot(
                    idleContent: .symbol(name: showCancel ? "xmark" : idleSymbol, size: 12, color: HimalayaColor.textSecondary(isDark)),
                    isLoading: isRunning, isConfirmed: effectiveConfirmed, checkmarkSize: 12,
                    checkmarkColor: green, spinnerTint: HimalayaColor.textSecondary(isDark), trailingSpacing: 6
                )
                ZStack {
                    Text(idleLabel).font(.system(size: 12.5, weight: .medium)).fixedSize(horizontal: true, vertical: false).hidden()
                    Text(cancelLabel).font(.system(size: 12.5, weight: .medium)).fixedSize(horizontal: true, vertical: false).hidden()
                    Text(confirmedLabel).font(.system(size: 12.5, weight: .medium)).fixedSize(horizontal: true, vertical: false).hidden()
                    Text(activeLabel).font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(effectiveConfirmed ? green : HimalayaColor.textPrimary(isDark))
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            .padding(.horizontal, 11)
            .frame(maxWidth: expandFullWidth ? .infinity : nil)
            .frame(height: HimalayaControlHeight.standard)
            .background(
                hoverPhase.isHovered ? HimalayaColor.controlSurfaceHover(isDark) : HimalayaColor.controlSurface(isDark),
                in: shape
            )
            .overlay(
                ZStack {
                    shape.strokeBorder(
                        effectiveConfirmed ? green.opacity(0.65) : HimalayaColor.borderControl(isDark, increasedContrast: increasedContrast),
                        lineWidth: 1
                    )
                    HimalayaFocusRing(shape: shape, isVisible: focusPhase.isKeyboard)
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
        .onHover { hoverPhase = $0 ? .hovered : .idle }
        .onChange(of: isFocused) { _, focused in
            focusPhase = (focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()) ? .keyboard : .idle
        }
        .task(id: isRunning) { await updateRevealPhase(running: isRunning) }
    }

    private func updateRevealPhase(running: Bool) async {
        guard running else { revealPhase = .hidden; return }
        sessionCounter = (sessionCounter &+ 1 == 0) ? 1 : (sessionCounter &+ 1)
        let expected = sessionCounter
        revealPhase = .waiting(taskID: expected)
        do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
        if !Task.isCancelled && isRunning && sessionCounter == expected {
            revealPhase = .revealed(taskID: expected)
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

    private struct PresetOption: Identifiable, Sendable, Equatable {
        let preset: UsageRangePreset; let title: String; let isSelected: Bool
        var id: UsageRangePreset { preset }
    }

    private static let firstRowPresets: [UsageRangePreset] = [.today, .last24h, .days7, .days14, .days30]

    private var customRangeButtonTitle: String {
        guard let custom = viewModel.customDateRange else { return l10n.usageRangeCustom }
        let s = custom.startDay.count >= 10 ? String(custom.startDay.dropFirst(5)) : custom.startDay
        let e = custom.endDay.count >= 10 ? String(custom.endDay.dropFirst(5)) : custom.endDay
        return custom.startDay == custom.endDay ? s : "\(s)–\(e)"
    }

    private func presetRow(_ items: [PresetOption], padX: CGFloat, isDark: Bool, onSelect: @escaping @MainActor @Sendable (UsageRangePreset) -> Void) -> some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        return ForEach(items) { @Sendable item in
            UsageAtelierInteractiveButton(
                shape: shape, visualHeight: 26, minHitHeight: 32, horizontalPadding: padX, haptic: .snap, isSelected: item.isSelected,
                background: { item.isSelected ? HimalayaColor.selectedNeutral(isDark) : ($0 ? HimalayaColor.hoverNeutral(isDark) : .clear) },
                action: { onSelect(item.preset) }
            ) { _ in
                Text(verbatim: item.title).font(.system(size: 12, weight: item.isSelected ? .semibold : .medium)).monospacedDigit()
                    .foregroundStyle(item.isSelected ? HimalayaColor.textPrimary(isDark) : HimalayaColor.textSecondary(isDark))
                    .lineLimit(1).fixedSize(horizontal: true, vertical: false)
            }
        }
    }

    private func customTriggerButton(padX: CGFloat, isDark: Bool) -> some View {
        let isSelected = viewModel.customDateRange != nil || activePopover == .customDate
        let accent = theme.accent
        let title = customRangeButtonTitle
        return UsageAtelierInteractiveButton(
            shape: RoundedRectangle(cornerRadius: 6, style: .continuous),
            visualHeight: 26, minHitHeight: 32, horizontalPadding: padX, haptic: .tap, isSelected: isSelected,
            background: { isSelected ? accent.opacity(0.12) : ($0 ? HimalayaColor.hoverNeutral(isDark) : .clear) },
            border: { _ in isSelected ? accent.opacity(0.30) : nil },
            action: {
                if activePopover == .customDate {
                    viewModel.cancelCustomDateDraft(); activePopover = .none
                } else {
                    viewModel.openCustomDateDraft(); activePopover = .customDate
                }
            }
        ) { _ in
            HStack(spacing: 4) {
                Text(verbatim: title).font(.system(size: 12, weight: isSelected ? .semibold : .medium)).monospacedDigit()
                    .foregroundStyle(isSelected ? accent : HimalayaColor.textSecondary(isDark))
                    .lineLimit(1).fixedSize(horizontal: true, vertical: false)
                HimalayaIcon("chevron.down", size: 9)
                    .foregroundStyle(isSelected ? accent.opacity(0.85) : HimalayaColor.textTertiary(isDark)).accessibilityHidden(true)
            }
        }
        .help(l10n.usageCustomDatePopoverTitle)
        .popover(isPresented: $activePopover.isCustomDatePresented, arrowEdge: .bottom) {
            UsageCustomDatePopoverCard(viewModel: viewModel, l10n: l10n)
        }
    }

    var body: some View {
        let isDark = colorScheme == .dark
        let selectedPreset = viewModel.selectedPresetSelection
        let chips = viewModel.activeScopeChips(l10n: l10n)
        let chipPadding: CGFloat = barLayout.isTwoRows ? 6 : 9
        let firstRowOptions = Self.firstRowPresets.map { PresetOption(preset: $0, title: l10n.usageRangePresetLabel($0), isSelected: selectedPreset == $0) }
        let allOption = [PresetOption(preset: .all, title: l10n.usageRangePresetLabel(.all), isSelected: selectedPreset == .all)]
        let onSelectPreset: @MainActor @Sendable (UsageRangePreset) -> Void = { viewModel.selectPresetRange($0) }

        VStack(alignment: .leading, spacing: 6) {
            if narrowLayout.isTwoByTwo {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 4) {
                        presetRow(firstRowOptions, padX: chipPadding, isDark: isDark, onSelect: onSelectPreset)
                        Spacer(minLength: 0)
                    }
                    HStack(spacing: 4) {
                        presetRow(allOption, padX: chipPadding, isDark: isDark, onSelect: onSelectPreset)
                        customTriggerButton(padX: chipPadding, isDark: isDark)
                        Spacer(minLength: 0)
                    }
                }
            } else {
                HStack(spacing: 4) {
                    presetRow(firstRowOptions + allOption, padX: chipPadding, isDark: isDark, onSelect: onSelectPreset)
                    customTriggerButton(padX: chipPadding, isDark: isDark)
                    Spacer(minLength: 0)
                }
            }

            if !chips.isEmpty {
                UsageActiveScopeChipsStrip(
                    chips: chips, l10n: l10n, accent: theme.accent, isDark: isDark,
                    onRemove: { viewModel.removeScopeChip($0) },
                    onClearAll: { viewModel.resetAllFilters() }
                )
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: chips.count)
        .usageObserveWidth { width in
            let nextBar = UsageControlBarLayoutMachine.next(from: barLayout, width: Double(width))
            if barLayout != nextBar { barLayout = nextBar }
            let nextNarrow = UsageHeroGridLayoutMachine.next(from: narrowLayout, width: Double(width))
            if narrowLayout != nextNarrow { narrowLayout = nextNarrow }
        }
        .onChange(of: viewModel.customDateDraft) { _, newDraft in
            if !newDraft.isOpen && activePopover == .customDate { activePopover = .none }
            else if newDraft.isOpen && activePopover != .customDate { activePopover = .customDate }
        }
        .onChange(of: activePopover) { _, newPopover in
            if newPopover != .customDate && viewModel.customDateDraft.isOpen { viewModel.cancelCustomDateDraft() }
        }
    }
}

// MARK: - Pessimistic Custom Date Popover Card (Native Graphical Calendar + `UsageCustomDateDraftMachine`)

private enum CustomDateCalendarField: Sendable, Equatable {
    case start
    case end
}

internal enum UsageCustomDateCalendarHelper {
    nonisolated static func parseDay(_ raw: String, calendar: Calendar = .current) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3,
              parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
              let year = Int(parts[0]),
              let month = Int(parts[1]),
              let day = Int(parts[2]),
              (1...12).contains(month),
              (1...31).contains(day)
        else {
            return nil
        }
        var comps = DateComponents()
        comps.calendar = calendar
        comps.year = year
        comps.month = month
        comps.day = day
        guard let date = calendar.date(from: comps) else { return nil }
        let verified = calendar.dateComponents([.year, .month, .day], from: date)
        guard verified.year == year, verified.month == month, verified.day == day else { return nil }
        return calendar.startOfDay(for: date)
    }

    nonisolated static func formatDay(_ date: Date, calendar: Calendar = .current) -> String {
        let comps = calendar.dateComponents([.year, .month, .day], from: date)
        let y = comps.year ?? 1970
        let m = comps.month ?? 1
        let d = comps.day ?? 1
        return String(format: "%04d-%02d-%02d", y, m, d)
    }
}

private struct UsageCustomDatePopoverCard: View {
    let viewModel: UsageViewModel
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.himalayaTheme) private var theme

    @State private var startDayInput: String = ""
    @State private var endDayInput: String = ""
    @State private var activeField: CustomDateCalendarField = .start
    @State private var calendarSelection: Date = Date()
    @FocusState private var focusedField: CustomDateCalendarField?

    private struct QuickDateOption: Identifiable, Sendable, Equatable {
        let id: String; let title: String; let startDay: String; let endDay: String
    }

    private func quickDateOptions() -> [QuickDateOption] {
        let cal = Calendar.current
        let today = cal.startOfDay(for: viewModel.effectiveReferenceDate)
        func key(_ date: Date) -> String { UsageCustomDateCalendarHelper.formatDay(date, calendar: cal) }
        let yesterday = cal.date(byAdding: .day, value: -1, to: today) ?? today
        let threeDaysAgo = cal.date(byAdding: .day, value: -2, to: today) ?? today
        let lastWeekStart = cal.date(byAdding: .day, value: -7, to: today) ?? yesterday
        let thisMonthStart = cal.date(from: cal.dateComponents([.year, .month], from: today)) ?? today
        let lastMonthEnd = cal.date(byAdding: .day, value: -1, to: thisMonthStart) ?? yesterday
        let lastMonthStart = cal.date(from: cal.dateComponents([.year, .month], from: lastMonthEnd)) ?? lastMonthEnd
        return [
            QuickDateOption(id: "yesterday", title: l10n.usageCustomDateQuickYesterday, startDay: key(yesterday), endDay: key(yesterday)),
            QuickDateOption(id: "last3d", title: l10n.usageCustomDateQuickLast3Days, startDay: key(threeDaysAgo), endDay: key(today)),
            QuickDateOption(id: "lastWeek", title: l10n.usageCustomDateQuickLastWeek, startDay: key(lastWeekStart), endDay: key(yesterday)),
            QuickDateOption(id: "thisMonth", title: l10n.usageCustomDateQuickThisMonth, startDay: key(thisMonthStart), endDay: key(today)),
            QuickDateOption(id: "lastMonth", title: l10n.usageCustomDateQuickLastMonth, startDay: key(lastMonthStart), endDay: key(lastMonthEnd))
        ]
    }

    private func syncCalendarSelectionFromActiveField() {
        let cal = Calendar.current
        let today = cal.startOfDay(for: viewModel.effectiveReferenceDate)
        let raw = activeField == .start ? startDayInput : endDayInput
        let parsed = UsageCustomDateCalendarHelper.parseDay(raw, calendar: cal) ?? today
        let target = min(parsed, today)
        if !cal.isDate(calendarSelection, inSameDayAs: target) {
            calendarSelection = target
        }
    }

    private func handleCalendarPickedDate(_ pickedDate: Date) {
        let cal = Calendar.current
        let today = cal.startOfDay(for: viewModel.effectiveReferenceDate)
        let clamped = min(cal.startOfDay(for: pickedDate), today)
        let formatted = UsageCustomDateCalendarHelper.formatDay(clamped, calendar: cal)
        let currentRaw = activeField == .start ? startDayInput : endDayInput
        guard formatted != currentRaw else { return }

        HimalayaHaptics.snap()
        switch activeField {
        case .start:
            startDayInput = formatted
            viewModel.updateCustomDateStart(formatted)
            if let currentEnd = UsageCustomDateCalendarHelper.parseDay(endDayInput, calendar: cal),
               clamped > currentEnd
            {
                endDayInput = formatted
                viewModel.updateCustomDateEnd(formatted)
            }
            activeField = .end
        case .end:
            if let currentStart = UsageCustomDateCalendarHelper.parseDay(startDayInput, calendar: cal),
               clamped < currentStart
            {
                startDayInput = formatted
                endDayInput = formatted
                viewModel.updateCustomDateStart(formatted)
                viewModel.updateCustomDateEnd(formatted)
            } else {
                endDayInput = formatted
                viewModel.updateCustomDateEnd(formatted)
            }
        }
    }

    var body: some View {
        let isDark = colorScheme == .dark
        let increasedContrast = colorSchemeContrast == .increased
        let draft = viewModel.customDateDraft
        let validationMessage = draft.validation.flatMap { l10n.usageCustomDateValidationMessage($0) }
        let inputShape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        let calendarCardShape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        let defaultStroke = HimalayaColor.borderControl(isDark, increasedContrast: increasedContrast)
        let startBorderStroke = validationMessage != nil
            ? HimalayaColor.statusRed(isDark).opacity(0.65)
            : (activeField == .start ? theme.accent.opacity(0.75) : defaultStroke)
        let endBorderStroke = validationMessage != nil
            ? HimalayaColor.statusRed(isDark).opacity(0.65)
            : (activeField == .end ? theme.accent.opacity(0.75) : defaultStroke)
        let options = quickDateOptions()
        let onSelectQuick: @MainActor @Sendable (String, String) -> Void = { start, end in
            _ = viewModel.applyQuickCustomDateRange(startDay: start, endDay: end)
        }
        let chipShape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        let cal = Calendar.current
        let today = cal.startOfDay(for: viewModel.effectiveReferenceDate)

        VStack(alignment: .leading, spacing: 12) {
            Text(l10n.usageCustomDatePopoverTitle).font(.system(size: 13, weight: .semibold)).foregroundStyle(HimalayaColor.textPrimary(isDark))

            HStack(spacing: 6) {
                ForEach(options) { @Sendable option in
                    UsageAtelierInteractiveButton(
                        shape: chipShape, visualHeight: 24, minHitHeight: 28, horizontalPadding: 7, haptic: .snap,
                        background: { $0 ? HimalayaColor.hoverNeutral(isDark) : HimalayaColor.segmentedTrack(isDark) },
                        action: { onSelectQuick(option.startDay, option.endDay) }
                    ) { hovered in
                        Text(verbatim: option.title).font(.system(size: 11, weight: .medium))
                            .foregroundStyle(hovered ? HimalayaColor.textPrimary(isDark) : HimalayaColor.textSecondary(isDark))
                            .lineLimit(1).fixedSize(horizontal: true, vertical: false)
                    }
                }
            }

            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(l10n.usageCustomDateStartLabel)
                        .font(.system(size: 11, weight: activeField == .start ? .semibold : .medium))
                        .foregroundStyle(activeField == .start ? theme.accent : HimalayaColor.textSecondary(isDark))
                    TextField(l10n.usageCustomDateFormatPlaceholder, text: $startDayInput)
                        .textFieldStyle(.plain).font(.system(size: 12, weight: .medium, design: .monospaced)).monospacedDigit()
                        .padding(.horizontal, 9).frame(height: HimalayaControlHeight.standard)
                        .background(HimalayaColor.inputSurface(isDark), in: inputShape)
                        .overlay(inputShape.strokeBorder(startBorderStroke, lineWidth: activeField == .start ? 1.5 : 1))
                        .focused($focusedField, equals: .start)
                        .accessibilityLabel(l10n.usageCustomDateStartLabel)
                        .onTapGesture { activeField = .start }
                        .onSubmit { if viewModel.customDateDraft.canCommit { _ = viewModel.commitCustomDateDraft() } }
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(l10n.usageCustomDateEndLabel)
                        .font(.system(size: 11, weight: activeField == .end ? .semibold : .medium))
                        .foregroundStyle(activeField == .end ? theme.accent : HimalayaColor.textSecondary(isDark))
                    TextField(l10n.usageCustomDateFormatPlaceholder, text: $endDayInput)
                        .textFieldStyle(.plain).font(.system(size: 12, weight: .medium, design: .monospaced)).monospacedDigit()
                        .padding(.horizontal, 9).frame(height: HimalayaControlHeight.standard)
                        .background(HimalayaColor.inputSurface(isDark), in: inputShape)
                        .overlay(inputShape.strokeBorder(endBorderStroke, lineWidth: activeField == .end ? 1.5 : 1))
                        .focused($focusedField, equals: .end)
                        .accessibilityLabel(l10n.usageCustomDateEndLabel)
                        .onTapGesture { activeField = .end }
                        .onSubmit { if viewModel.customDateDraft.canCommit { _ = viewModel.commitCustomDateDraft() } }
                }
            }

            HStack {
                Spacer(minLength: 0)
                DatePicker(
                    activeField == .start ? l10n.usageCustomDateStartLabel : l10n.usageCustomDateEndLabel,
                    selection: $calendarSelection,
                    in: ...today,
                    displayedComponents: .date
                )
                .datePickerStyle(.graphical)
                .labelsHidden()
                Spacer(minLength: 0)
            }
            .padding(.vertical, 6)
            .padding(.horizontal, 8)
            .background(HimalayaColor.cardSurface(isDark), in: calendarCardShape)
            .overlay(calendarCardShape.strokeBorder(HimalayaColor.borderSubtle(isDark, increasedContrast: increasedContrast), lineWidth: 1))

            if let validationMessage {
                HStack(spacing: 6) {
                    HimalayaIcon("exclamationmark.circle", size: 11.5).foregroundStyle(HimalayaColor.statusRed(isDark)).accessibilityHidden(true)
                    Text(verbatim: validationMessage).font(.system(size: 11, weight: .medium))
                        .foregroundStyle(HimalayaColor.statusRed(isDark)).fixedSize(horizontal: false, vertical: true)
                }
            }

            HStack(spacing: 8) {
                Spacer(minLength: 0)
                HimalayaSecondaryButton(l10n.usageCustomDateCancel) { viewModel.cancelCustomDateDraft() }
                HimalayaPrimaryButton(l10n.usageCustomDateApply, isDisabled: !draft.canCommit) { _ = viewModel.commitCustomDateDraft() }
            }
        }
        .padding(14).frame(width: 344)
        .onAppear {
            startDayInput = viewModel.customDateDraft.startDay ?? ""
            endDayInput = viewModel.customDateDraft.endDay ?? ""
            activeField = .start
            syncCalendarSelectionFromActiveField()
        }
        .onChange(of: focusedField) { _, next in
            if let next { activeField = next }
        }
        .onChange(of: activeField) { _, _ in
            syncCalendarSelectionFromActiveField()
        }
        .onChange(of: calendarSelection) { _, picked in
            handleCalendarPickedDate(picked)
        }
        .onChange(of: startDayInput) { _, val in
            if viewModel.customDateDraft.startDay != val { viewModel.updateCustomDateStart(val) }
            if activeField == .start { syncCalendarSelectionFromActiveField() }
        }
        .onChange(of: endDayInput) { _, val in
            if viewModel.customDateDraft.endDay != val { viewModel.updateCustomDateEnd(val) }
            if activeField == .end { syncCalendarSelectionFromActiveField() }
        }
        .onChange(of: viewModel.customDateDraft) { _, newDraft in
            if let s = newDraft.startDay, s != startDayInput { startDayInput = s }
            if let e = newDraft.endDay, e != endDayInput { endDayInput = e }
            syncCalendarSelectionFromActiveField()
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
    let onClearAll: @MainActor @Sendable () -> Void

    var body: some View {
        let currentL10n = l10n, chipAccent = accent, dark = isDark, removeAction = onRemove
        let shape = Capsule(style: .continuous)

        HimalayaScrollView(.horizontal, indicators: .hidden) {
            HStack(spacing: 6) {
                ForEach(chips) { @Sendable chip in
                    let removeHelp = currentL10n.usageScopeChipRemoveHelp(chip.label)
                    UsageAtelierInteractiveButton(
                        shape: shape, visualHeight: HimalayaControlHeight.badge, minHitHeight: 30, horizontalPadding: 9, haptic: .tap,
                        background: { chipAccent.opacity($0 ? 0.16 : 0.10) },
                        border: { _ in chipAccent.opacity(0.28) },
                        action: { removeAction(chip.kind) }
                    ) { hovered in
                        HStack(spacing: 5) {
                            Text(verbatim: chip.label).font(.system(size: 11, weight: .medium)).monospacedDigit()
                                .foregroundStyle(chipAccent).lineLimit(1)
                            HimalayaIcon("xmark", size: 8.5).foregroundStyle(chipAccent.opacity(hovered ? 1.0 : 0.72)).accessibilityHidden(true)
                        }
                    }
                    .help(removeHelp).accessibilityLabel(removeHelp)
                }

                UsageAtelierInteractiveButton(
                    shape: shape, visualHeight: HimalayaControlHeight.badge, minHitHeight: 30, horizontalPadding: 8, haptic: .tap,
                    background: { $0 ? HimalayaColor.hoverNeutral(dark) : .clear },
                    action: onClearAll
                ) { hovered in
                    Text(verbatim: l10n.usageClearAllFilters).font(.system(size: 11, weight: .medium))
                        .foregroundStyle(hovered ? HimalayaColor.textPrimary(dark) : HimalayaColor.textTertiary(dark)).lineLimit(1)
                }
                .help(l10n.usageClearAllFiltersHelp).accessibilityLabel(l10n.usageClearAllFiltersHelp)
            }
            .padding(.vertical, 1)
        }
    }
}

import AppKit
import HimalayaCore
import HimalayaDesign
import SwiftUI

private enum SentinelWorkbenchLayout: Equatable, Sendable {
    case split
    case narrow

    static let breakpoint: CGFloat = 680
    static let hysteresisHalfBand: CGFloat = 7

    static func classify(width: CGFloat) -> SentinelWorkbenchLayout {
        width < breakpoint ? .narrow : .split
    }

    static func classify(width: CGFloat, current: SentinelWorkbenchLayout) -> SentinelWorkbenchLayout {
        switch current {
        case .split:
            return width < (breakpoint - hysteresisHalfBand) ? .narrow : .split
        case .narrow:
            return width >= (breakpoint + hysteresisHalfBand) ? .split : .narrow
        }
    }
}

private enum DetailKPIStripLayout: Equatable, Sendable {
    case fiveColumns
    case threeColumns

    static let breakpoint: CGFloat = 410
    static let hysteresisHalfBand: CGFloat = 7

    static func classify(width: CGFloat) -> DetailKPIStripLayout {
        width < breakpoint ? .threeColumns : .fiveColumns
    }

    static func classify(width: CGFloat, current: DetailKPIStripLayout) -> DetailKPIStripLayout {
        switch current {
        case .fiveColumns:
            return width < (breakpoint - hysteresisHalfBand) ? .threeColumns : .fiveColumns
        case .threeColumns:
            return width >= (breakpoint + hysteresisHalfBand) ? .fiveColumns : .threeColumns
        }
    }
}

private struct WorkbenchTargetRowPayload: Identifiable, Sendable, Equatable {
    let id: String
    let metrics: ProxyTargetMetricsSnapshot
    let isSelected: Bool
    let isProbing: Bool
    let isNarrow: Bool
}

private struct CategoryChipItem: Identifiable, Sendable, Equatable {
    let id: ProbeCategoryFilter
    let title: String
    let count: Int

    nonisolated init(id: ProbeCategoryFilter, title: String, count: Int) {
        self.id = id
        self.title = title
        self.count = count
    }
}

/// Tab 01 · Split Workbench (280-320pt Fixed-Order Master List + Adaptive Detail Pane;
/// <680pt True Master-Detail Drill-Down with Back Bar, Zero Inline Probing Icons,
/// Single Hairline 5-Metric KPI Strip & HimalayaKeyboardSafety-Gated Shortcuts).
internal struct ProxyAIServicesCardView: View {
    @Bindable var sentinel: ProxySentinelViewModel
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var layout: SentinelWorkbenchLayout = .split
    @State private var measuredWidth: CGFloat = 860
    @State private var hasMeasuredWidth = false
    @State private var narrowPushedDetail = false
    @State private var confirmedTargetIDs: Set<String> = []
    @State private var confirmTasks: [String: Task<Void, Never>] = [:]
    @State private var previousProbingIDs: Set<String> = []

    var body: some View {
        let isDark = colorScheme == .dark
        let visibleTargets = sentinel.visibleEnabledTargets
        let selectedTarget = sentinel.selectedTarget
        let selectedID = selectedTarget?.id
        let isNarrow = (layout == .narrow)
        let payloads: [WorkbenchTargetRowPayload] = visibleTargets.map { target in
            WorkbenchTargetRowPayload(
                id: target.id,
                metrics: sentinel.metrics(for: target),
                isSelected: !isNarrow && (target.id == selectedID),
                isProbing: sentinel.isProbingTarget(target.id),
                isNarrow: isNarrow
            )
        }
        let anomalyCount = payloads.filter { payload in
            guard let status = payload.metrics.latest?.status else { return false }
            return status != .ok
        }.count
        let masterWidth = min(320, max(280, floor(measuredWidth * 0.34)))

        ZStack(alignment: .topLeading) {
            if isNarrow {
                if narrowPushedDetail, let activeMetrics = sentinel.selectedTargetMetrics {
                    WorkbenchDetailCardView(
                        metrics: activeMetrics,
                        selectedRange: sentinel.selectedTimeRange,
                        isNarrow: true,
                        isProbing: sentinel.isProbingTarget(activeMetrics.target.id),
                        isConfirmed: confirmedTargetIDs.contains(activeMetrics.target.id),
                        l10n: l10n,
                        onBack: {
                            withAnimation(HimalayaMotion.fast(reduceMotion: reduceMotion)) {
                                narrowPushedDetail = false
                            }
                        },
                        onReprobe: {
                            sentinel.reprobeSingleTarget(id: activeMetrics.target.id)
                        },
                        onSelectRange: { range in
                            sentinel.selectedTimeRange = range
                        },
                        onOpenRouteTab: {
                            withAnimation(HimalayaMotion.fast(reduceMotion: reduceMotion)) {
                                sentinel.activeSection = .routePath
                            }
                        }
                    )
                } else {
                    masterListCard(
                        payloads: payloads,
                        anomalyCount: anomalyCount,
                        isDark: isDark,
                        isNarrow: true
                    )
                }
            } else {
                HStack(alignment: .top, spacing: 14) {
                    masterListCard(
                        payloads: payloads,
                        anomalyCount: anomalyCount,
                        isDark: isDark,
                        isNarrow: false
                    )
                    .frame(width: masterWidth)

                    if let activeMetrics = sentinel.selectedTargetMetrics {
                        WorkbenchDetailCardView(
                            metrics: activeMetrics,
                            selectedRange: sentinel.selectedTimeRange,
                            isNarrow: false,
                            isProbing: sentinel.isProbingTarget(activeMetrics.target.id),
                            isConfirmed: confirmedTargetIDs.contains(activeMetrics.target.id),
                            l10n: l10n,
                            onBack: nil,
                            onReprobe: {
                                sentinel.reprobeSingleTarget(id: activeMetrics.target.id)
                            },
                            onSelectRange: { range in
                                sentinel.selectedTimeRange = range
                            },
                            onOpenRouteTab: {
                                withAnimation(HimalayaMotion.fast(reduceMotion: reduceMotion)) {
                                    sentinel.activeSection = .routePath
                                }
                            }
                        )
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                    } else {
                        ConcentricCard {
                            Text(l10n.sentinelNoTargetsInCategory)
                                .font(.system(size: 12.5))
                                .foregroundStyle(HimalayaColor.textSecondary(isDark))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.vertical, 24)
                                .padding(.horizontal, 6)
                        }
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { width in
            guard width > 0 else { return }
            measuredWidth = width
            let next: SentinelWorkbenchLayout
            if hasMeasuredWidth {
                next = SentinelWorkbenchLayout.classify(width: width, current: layout)
            } else {
                hasMeasuredWidth = true
                next = SentinelWorkbenchLayout.classify(width: width)
            }
            if layout != next {
                layout = next
                if next == .split {
                    narrowPushedDetail = false
                }
            }
        }
        .onChange(of: sentinel.probingTargetIDs) { _, currentProbing in
            let finished = previousProbingIDs.subtracting(currentProbing)
            previousProbingIDs = currentProbing
            // Show brief non-blocking Hitstop confirmation on targets that just completed probing
            if !sentinel.isSweeping {
                for id in finished where sentinel.latestSampleByTargetID[id] != nil {
                    markTargetConfirmed(id)
                }
            }
        }
        .onDisappear {
            for (_, task) in confirmTasks { task.cancel() }
            confirmTasks.removeAll()
        }
        .onKeyPress(phases: .down) { keyPress in
            handleWorkbenchKeyPress(keyPress, visibleTargets: visibleTargets)
        }
    }

    // MARK: - Master List Card

    @ViewBuilder
    private func masterListCard(
        payloads: [WorkbenchTargetRowPayload],
        anomalyCount: Int,
        isDark: Bool,
        isNarrow: Bool
    ) -> some View {
        let enabledTargets = sentinel.enabledTargets
        let hasCustom = enabledTargets.contains { $0.category == .custom }
        let chipFilters: [ProbeCategoryFilter] = hasCustom
            ? [.all, .ai, .dev, .general, .custom]
            : [.all, .ai, .dev, .general]
        let chips: [CategoryChipItem] = chipFilters.map { filter in
            let count = filter == .all
                ? enabledTargets.count
                : enabledTargets.filter { filter.matches($0.category) }.count
            return CategoryChipItem(
                id: filter,
                title: l10n.sentinelCategoryFilterTitle(filter),
                count: count
            )
        }
        let cardL10n = l10n
        let onSelectTarget: @MainActor @Sendable (String) -> Void = { id in
            sentinel.selectedTargetID = id
            if isNarrow {
                withAnimation(HimalayaMotion.fast(reduceMotion: reduceMotion)) {
                    narrowPushedDetail = true
                }
            }
        }
        let onSelectCategory: @MainActor @Sendable (ProbeCategoryFilter) -> Void = { filter in
            sentinel.selectedCategory = filter
        }

        ConcentricCard {
            VStack(alignment: .leading, spacing: 10) {
                // Top bar: Section label + Anomaly badge + Manage Targets button
                HStack(spacing: 8) {
                    Text(l10n.sentinelTabConnectivity)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                        .lineLimit(1)
                        .padding(.leading, 4)

                    if anomalyCount > 0 {
                        HimalayaBadge(
                            "\(anomalyCount)",
                            tone: .red,
                            leading: .dot(.red),
                            monospaced: true
                        )
                    }

                    Spacer(minLength: 4)

                    CompactManageTargetsButton(
                        title: l10n.sentinelManageTargets,
                        helpText: l10n.sentinelManageTargetsHelp
                    ) {
                        sentinel.openTargetCatalogSheet()
                    }
                }

                // Category filter chips (wrapping flow layout prevents narrow/localized overflow)
                let currentCategory = sentinel.selectedCategory
                WorkbenchChipFlowLayout(horizontalSpacing: 4, verticalSpacing: 4) {
                    ForEach(chips) { @Sendable chip in
                        WorkbenchCategoryChipButton(
                            item: chip,
                            isSelected: currentCategory == chip.id,
                            isDark: isDark,
                            onSelect: onSelectCategory
                        )
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                HimalayaRowDivider()

                if payloads.isEmpty {
                    Text(l10n.sentinelNoTargetsInCategory)
                        .font(.system(size: 12))
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 16)
                        .padding(.horizontal, 6)
                } else {
                    VStack(spacing: 3) {
                        ForEach(payloads) { @Sendable payload in
                            WorkbenchTargetRowView(
                                payload: payload,
                                l10n: cardL10n,
                                onSelect: onSelectTarget
                            )
                        }
                    }
                }
            }
        }
    }

    // MARK: - Keyboard Handling (HimalayaKeyboardSafety Gated)

    private func handleWorkbenchKeyPress(
        _ keyPress: KeyPress,
        visibleTargets: [ProbeTarget]
    ) -> KeyPress.Result {
        guard HimalayaKeyboardSafety.canHandleCustomKeyEvent() else {
            return .ignored
        }
        if NSApp?.keyWindow?.firstResponder is NSTextView {
            return .ignored
        }

        if keyPress.key == .escape, layout == .narrow, narrowPushedDetail {
            withAnimation(HimalayaMotion.fast(reduceMotion: reduceMotion)) {
                narrowPushedDetail = false
            }
            return .handled
        }

        if keyPress.key == .downArrow, !visibleTargets.isEmpty {
            let currentIdx = visibleTargets.firstIndex { $0.id == sentinel.selectedTarget?.id } ?? -1
            let nextIdx = (currentIdx + 1) % visibleTargets.count
            sentinel.selectedTargetID = visibleTargets[nextIdx].id
            HimalayaHaptics.snap()
            return .handled
        }

        if keyPress.key == .upArrow, !visibleTargets.isEmpty {
            let currentIdx = visibleTargets.firstIndex { $0.id == sentinel.selectedTarget?.id } ?? 0
            let prevIdx = (currentIdx - 1 + visibleTargets.count) % visibleTargets.count
            sentinel.selectedTargetID = visibleTargets[prevIdx].id
            HimalayaHaptics.snap()
            return .handled
        }

        let chars = keyPress.characters.lowercased()
        if chars == "r", let active = sentinel.selectedTarget {
            sentinel.reprobeSingleTarget(id: active.id)
            HimalayaHaptics.tap()
            return .handled
        }
        if chars == "1" {
            sentinel.selectedTimeRange = .recent
            HimalayaHaptics.snap()
            return .handled
        }
        if chars == "2" {
            sentinel.selectedTimeRange = .hour1
            HimalayaHaptics.snap()
            return .handled
        }
        if chars == "3" {
            sentinel.selectedTimeRange = .hours24
            HimalayaHaptics.snap()
            return .handled
        }
        if chars == "4" {
            sentinel.selectedTimeRange = .days7
            HimalayaHaptics.snap()
            return .handled
        }

        return .ignored
    }

    private func markTargetConfirmed(_ id: String) {
        confirmedTargetIDs.insert(id)
        confirmTasks[id]?.cancel()
        confirmTasks[id] = Task { @MainActor in
            do {
                try await Task.sleep(for: .milliseconds(950))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            confirmedTargetIDs.remove(id)
            confirmTasks.removeValue(forKey: id)
        }
    }
}

// MARK: - Master List Row (Zero Inline Spinners/Checkmarks, Smooth Opacity Dimming Only)

private struct WorkbenchTargetRowView: View {
    let payload: WorkbenchTargetRowPayload
    let l10n: L10n
    let onSelect: @MainActor @Sendable (String) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    nonisolated init(
        payload: WorkbenchTargetRowPayload,
        l10n: L10n,
        onSelect: @escaping @MainActor @Sendable (String) -> Void
    ) {
        self.payload = payload
        self.l10n = l10n
        self.onSelect = onSelect
    }

    var body: some View {
        let isDark = colorScheme == .dark
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        let latest = payload.metrics.latest
        let dotColor = Self.statusColor(for: latest?.status, isDark: isDark)
        let latencyText = Self.formattedLatency(latest: latest, l10n: l10n)
        let latencyColor: Color = (latest?.status == .ok || latest == nil)
            ? HimalayaColor.textPrimary(isDark)
            : dotColor
        let subtitle = Self.formattedSubtitle(metrics: payload.metrics, l10n: l10n)
        let isErrorStatus = (latest?.status == .unreachable || latest?.status == .restricted)
        let sparkValues = payload.metrics.chartPoints.suffix(12).map(\.latencyMs)

        Button {
            HimalayaHaptics.snap()
            onSelect(payload.id)
        } label: {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 7) {
                        Circle()
                            .fill(dotColor)
                            .frame(width: 7, height: 7)
                        Text(verbatim: payload.metrics.target.name)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(HimalayaColor.textPrimary(isDark))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }

                    if let subtitle {
                        Text(verbatim: subtitle)
                            .font(.system(size: 11, weight: isErrorStatus ? .medium : .regular, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(isErrorStatus ? dotColor : HimalayaColor.textTertiary(isDark))
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .padding(.leading, 14)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                HStack(spacing: 8) {
                    MiniSparklineView(
                        values: Array(sparkValues),
                        status: latest?.status,
                        isDark: isDark
                    )
                    .frame(width: 46, height: 16)
                    .accessibilityHidden(true)

                    Text(verbatim: latencyText)
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(latencyColor)
                        .opacity(payload.isProbing ? 0.42 : 1.0)
                        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: payload.isProbing)
                        .frame(width: 56, alignment: .trailing)
                        .lineLimit(1)

                    if payload.isNarrow {
                        HimalayaIcon("chevron.right", size: 10.5)
                            .foregroundStyle(HimalayaColor.textTertiary(isDark))
                            .accessibilityHidden(true)
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(minHeight: HimalayaHitTarget.minimum)
            .background(
                payload.isSelected
                    ? theme.accent.opacity(isDark ? 0.14 : 0.08)
                    : (isHovered ? HimalayaColor.hoverNeutral(isDark) : Color.clear),
                in: shape
            )
            .overlay(
                ZStack {
                    shape.strokeBorder(
                        payload.isSelected ? theme.accent.opacity(0.38) : Color.clear,
                        lineWidth: 1
                    )
                    HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused)
                }
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .focused($isFocused)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: payload.isSelected)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isHovered)
        .onHover { isHovered = $0 }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }

    private static func statusColor(for status: ProbeTargetStatus?, isDark: Bool) -> Color {
        switch status {
        case .ok: return HimalayaColor.statusGreen(isDark)
        case .highLatency: return HimalayaColor.statusAmber(isDark)
        case .restricted, .unreachable: return HimalayaColor.statusRed(isDark)
        case .none: return HimalayaColor.textTertiary(isDark)
        }
    }

    private static func formattedLatency(latest: ProbeTargetSample?, l10n: L10n) -> String {
        guard let latest else { return l10n.sentinelStatusUntested }
        switch latest.status {
        case .ok, .highLatency:
            return latest.latencyMs.map { "\($0) ms" } ?? "— ms"
        case .restricted:
            return l10n.sentinelStatusRestricted
        case .unreachable:
            return l10n.sentinelStatusUnreachable
        }
    }

    private static func formattedSubtitle(metrics: ProxyTargetMetricsSnapshot, l10n: L10n) -> String? {
        guard let latest = metrics.latest, latest.status != .ok else {
            return nil
        }
        if let code = latest.httpStatusCode {
            return "HTTP \(code)"
        }
        if let detail = latest.detail, !detail.isEmpty {
            return detail
        }
        switch latest.status {
        case .ok: return nil
        case .highLatency: return l10n.sentinelStatusReachable
        case .restricted: return l10n.sentinelStatusRestricted
        case .unreachable: return l10n.sentinelStatusUnreachable
        }
    }
}

// MARK: - Detail Pane (Back Bar on Narrow + Width-Locked Reprobe + Conditional Attribution + 5-Metric KPI Strip + Chart)

private struct WorkbenchDetailCardView: View {
    let metrics: ProxyTargetMetricsSnapshot
    let selectedRange: ProxyMonitorTimeRange
    let isNarrow: Bool
    let isProbing: Bool
    let isConfirmed: Bool
    let l10n: L10n
    let onBack: (() -> Void)?
    let onReprobe: () -> Void
    let onSelectRange: @MainActor @Sendable (ProxyMonitorTimeRange) -> Void
    let onOpenRouteTab: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var kpiLayout: DetailKPIStripLayout = .fiveColumns
    @State private var hasMeasuredKPI = false
    @State private var reprobeRevealPhase: ProbingRevealPhase = .hidden
    @State private var reprobeRunCounter: UInt64 = 0

    var body: some View {
        let isDark = colorScheme == .dark
        let latest = metrics.latest
        let status = latest?.status
        let dotColor = Self.statusColor(for: status, isDark: isDark)
        let badgeTone = Self.badgeTone(for: status)
        let statusCodeText = Self.statusCodeLabel(latest: latest, l10n: l10n)
        let showProbingText = isProbing && reprobeRevealPhase.isRevealed(for: reprobeRunCounter)

        ConcentricCard {
            VStack(alignment: .leading, spacing: 14) {
                if isNarrow, let onBack {
                    HStack(spacing: 8) {
                        HimalayaSecondaryButton(
                            l10n.sentinelBackToTargetList,
                            systemImage: "chevron.left",
                            action: onBack
                        )

                        Spacer(minLength: 6)

                        SingleReprobeActionButton(
                            idleLabel: l10n.sentinelReprobeSingleShort,
                            probingLabel: l10n.sentinelSweepingShort,
                            confirmedLabel: l10n.sentinelReprobeCompletedShort,
                            isProbing: showProbingText,
                            isConfirmed: isConfirmed && !isProbing,
                            helpText: l10n.sentinelReprobeServiceHelp,
                            action: onReprobe
                        )
                    }

                    HimalayaRowDivider()
                }

                // Detail Header
                HStack(alignment: .center, spacing: 10) {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 7) {
                            Circle()
                                .fill(dotColor)
                                .frame(width: 9, height: 9)

                            Text(verbatim: metrics.target.name)
                                .font(.system(size: 14.5, weight: .semibold))
                                .foregroundStyle(HimalayaColor.textPrimary(isDark))
                                .lineLimit(1)

                            HimalayaBadge(statusCodeText, tone: badgeTone, monospaced: true)
                        }

                        Text(verbatim: metrics.target.hostLabel)
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(HimalayaColor.textTertiary(isDark))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .padding(.leading, 16)
                    }

                    Spacer(minLength: 8)

                    if !isNarrow {
                        SingleReprobeActionButton(
                            idleLabel: l10n.sentinelReprobeSingleShort,
                            probingLabel: l10n.sentinelSweepingShort,
                            confirmedLabel: l10n.sentinelReprobeCompletedShort,
                            isProbing: showProbingText,
                            isConfirmed: isConfirmed && !isProbing,
                            helpText: l10n.sentinelReprobeServiceHelp,
                            action: onReprobe
                        )
                    }
                }

                // Conditional Anomaly Attribution Strip (Hidden When Healthy)
                if let reason = resolvedAnomalyReason(latest: latest) {
                    let bannerTint = dotColor
                    let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)

                    HStack(spacing: 10) {
                        Text(reason)
                            .font(.system(size: 12))
                            .foregroundStyle(bannerTint)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)

                        InlineLinkActionButton(
                            title: l10n.sentinelTabRoutePath,
                            tint: bannerTint,
                            action: onOpenRouteTab
                        )
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(bannerTint.opacity(isDark ? 0.14 : 0.09), in: shape)
                    .overlay(shape.strokeBorder(bannerTint.opacity(0.28), lineWidth: 1))
                }

                // Single Hairline 5-Metric KPI Strip (Zero Nested Cards)
                VStack(spacing: 0) {
                    HimalayaRowDivider()

                    HStack(spacing: 0) {
                        kpiColumn(
                            label: l10n.sentinelMetricCurrent,
                            value: Self.formattedCurrentKPI(latest: latest, l10n: l10n),
                            valueColor: (status == .ok || status == nil) ? HimalayaColor.textPrimary(isDark) : dotColor,
                            isDark: isDark
                        )

                        kpiVerticalDivider(isDark: isDark)

                        kpiColumn(
                            label: l10n.sentinelMetricP50,
                            value: metrics.p50Ms.map { "\($0) ms" } ?? "—",
                            valueColor: HimalayaColor.textPrimary(isDark),
                            isDark: isDark
                        )

                        if kpiLayout == .fiveColumns {
                            kpiVerticalDivider(isDark: isDark)

                            kpiColumn(
                                label: l10n.sentinelMetricP95,
                                value: metrics.p95Ms.map { "\($0) ms" } ?? "—",
                                valueColor: HimalayaColor.textPrimary(isDark),
                                isDark: isDark
                            )

                            kpiVerticalDivider(isDark: isDark)

                            kpiColumn(
                                label: l10n.sentinelMetricJitter,
                                value: metrics.jitterMs.map { "±\($0) ms" } ?? "—",
                                valueColor: HimalayaColor.textPrimary(isDark),
                                isDark: isDark
                            )
                        }

                        kpiVerticalDivider(isDark: isDark)

                        kpiColumn(
                            label: l10n.sentinelMetricUptime,
                            value: metrics.uptimePercent.map { String(format: "%.0f%%", $0) } ?? "—",
                            valueColor: HimalayaColor.textPrimary(isDark),
                            isDark: isDark
                        )
                    }
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity)
                    .onGeometryChange(for: CGFloat.self) { proxy in
                        proxy.size.width
                    } action: { width in
                        guard width > 0 else { return }
                        let next: DetailKPIStripLayout
                        if hasMeasuredKPI {
                            next = DetailKPIStripLayout.classify(width: width, current: kpiLayout)
                        } else {
                            hasMeasuredKPI = true
                            next = DetailKPIStripLayout.classify(width: width)
                        }
                        if kpiLayout != next {
                            kpiLayout = next
                        }
                    }

                    HimalayaRowDivider()
                }

                // Flagship Latency Trend Chart
                ProxyLatencyTrendChartView(
                    metrics: metrics,
                    selectedRange: selectedRange,
                    l10n: l10n,
                    onSelectRange: onSelectRange
                )
            }
            .padding(4)
        }
        .onChange(of: isProbing) { _, probing in
            if probing {
                reprobeRunCounter &+= 1
                if reprobeRunCounter == 0 { reprobeRunCounter = 1 }
            } else {
                reprobeRevealPhase = .hidden
            }
        }
        .task(id: reprobeRunCounter) {
            guard isProbing, reprobeRunCounter != 0 else {
                reprobeRevealPhase = .hidden
                return
            }
            let currentID = reprobeRunCounter
            reprobeRevealPhase = .waiting(taskID: currentID)
            do {
                try await Task.sleep(for: .milliseconds(150))
            } catch {
                return
            }
            if !Task.isCancelled && isProbing && reprobeRunCounter == currentID {
                reprobeRevealPhase = .revealed(taskID: currentID)
            }
        }
    }

    private func kpiColumn(label: String, value: String, valueColor: Color, isDark: Bool) -> some View {
        VStack(spacing: 3) {
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                .lineLimit(1)
            Text(verbatim: value)
                .font(.system(size: 13.5, weight: .semibold, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(valueColor)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .padding(.horizontal, 6)
        .frame(maxWidth: .infinity)
    }

    private func kpiVerticalDivider(isDark: Bool) -> some View {
        Rectangle()
            .fill(HimalayaColor.borderSubtle(isDark))
            .frame(width: 1, height: 28)
    }

    private func resolvedAnomalyReason(latest: ProbeTargetSample?) -> String? {
        guard let latest else { return nil }
        switch latest.status {
        case .ok:
            return nil
        case .restricted:
            return l10n.sentinelAnomalyHintRestricted
        case .unreachable:
            return l10n.sentinelAnomalyHintUnreachable
        case .highLatency:
            return l10n.sentinelAlertBannerTitle(for: .highLatency)
        }
    }

    private static func statusColor(for status: ProbeTargetStatus?, isDark: Bool) -> Color {
        switch status {
        case .ok: return HimalayaColor.statusGreen(isDark)
        case .highLatency: return HimalayaColor.statusAmber(isDark)
        case .restricted, .unreachable: return HimalayaColor.statusRed(isDark)
        case .none: return HimalayaColor.textTertiary(isDark)
        }
    }

    private static func badgeTone(for status: ProbeTargetStatus?) -> HimalayaBadgeTone {
        switch status {
        case .ok: return .green
        case .highLatency: return .amber
        case .restricted, .unreachable: return .red
        case .none: return .neutral
        }
    }

    private static func statusCodeLabel(latest: ProbeTargetSample?, l10n: L10n) -> String {
        guard let latest else { return l10n.sentinelStatusUntested }
        if let code = latest.httpStatusCode {
            return "HTTP \(code)"
        }
        switch latest.status {
        case .ok, .highLatency: return l10n.sentinelStatusReachable
        case .restricted: return l10n.sentinelStatusRestricted
        case .unreachable: return l10n.sentinelStatusUnreachable
        }
    }

    private static func formattedCurrentKPI(latest: ProbeTargetSample?, l10n: L10n) -> String {
        guard let latest else { return l10n.sentinelStatusUntested }
        switch latest.status {
        case .ok, .highLatency:
            return latest.latencyMs.map { "\($0) ms" } ?? "—"
        case .restricted:
            return l10n.sentinelStatusRestricted
        case .unreachable:
            return l10n.sentinelStatusUnreachable
        }
    }
}

// MARK: - Width-Locked Single-Target Reprobe Button (0.0px Shift + Non-Blocking Hitstop)

private struct SingleReprobeActionButton: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let idleLabel: String
    let probingLabel: String
    let confirmedLabel: String
    let isProbing: Bool
    let isConfirmed: Bool
    let helpText: String
    let action: () -> Void

    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    var body: some View {
        let isDark = colorScheme == .dark
        let increasedContrast = colorSchemeContrast == .increased
        let shape = RoundedRectangle(cornerRadius: HimalayaRadius.control, style: .continuous)
        let green = HimalayaColor.statusGreen(isDark)

        let liveLabel: String = if isProbing {
            probingLabel
        } else if isConfirmed {
            confirmedLabel
        } else {
            idleLabel
        }

        Button {
            HimalayaHaptics.tap()
            action()
        } label: {
            ZStack {
                Text(idleLabel)
                    .font(.system(size: 12.5, weight: .medium))
                    .fixedSize(horizontal: true, vertical: false)
                    .hidden()
                Text(probingLabel)
                    .font(.system(size: 12.5, weight: .medium))
                    .fixedSize(horizontal: true, vertical: false)
                    .hidden()
                Text(confirmedLabel)
                    .font(.system(size: 12.5, weight: .medium))
                    .fixedSize(horizontal: true, vertical: false)
                    .hidden()

                Text(liveLabel)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(isConfirmed ? green : HimalayaColor.textPrimary(isDark))
                    .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, 12)
            .frame(height: HimalayaControlHeight.standard)
            .background(
                isHovered
                    ? HimalayaColor.controlSurfaceHover(isDark)
                    : HimalayaColor.controlSurface(isDark),
                in: shape
            )
            .overlay(
                ZStack {
                    shape.strokeBorder(
                        isConfirmed
                            ? green.opacity(0.60)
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
        .help(helpText)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isHovered)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isConfirmed)
        .onHover { isHovered = $0 }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }
}

// MARK: - Compact Master Pane Helper Buttons

private struct CompactManageTargetsButton: View {
    let title: String
    let helpText: String
    let action: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    var body: some View {
        let isDark = colorScheme == .dark
        let increasedContrast = colorSchemeContrast == .increased
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)

        Button {
            HimalayaHaptics.tap()
            action()
        } label: {
            HStack(spacing: 4) {
                HimalayaIcon("plus", size: 11)
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
                Text(title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                    .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, 9)
            .frame(height: 28)
            .background(
                isHovered
                    ? HimalayaColor.controlSurfaceHover(isDark)
                    : HimalayaColor.controlSurface(isDark),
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
        .buttonStyle(HimalayaPressButtonStyle())
        .focusEffectDisabled()
        .focused($isFocused)
        .help(helpText)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isHovered)
        .onHover { isHovered = $0 }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }
}

private struct WorkbenchChipFlowLayout: Layout {
    let horizontalSpacing: CGFloat
    let verticalSpacing: CGFloat

    nonisolated init(horizontalSpacing: CGFloat = 4, verticalSpacing: CGFloat = 4) {
        self.horizontalSpacing = horizontalSpacing
        self.verticalSpacing = verticalSpacing
    }

    nonisolated func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var curX: CGFloat = 0
        var curY: CGFloat = 0
        var rowHeight: CGFloat = 0
        var totalWidth: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if curX > 0 && curX + size.width > maxWidth {
                curY += rowHeight + verticalSpacing
                curX = 0
                rowHeight = 0
            }
            curX += size.width + horizontalSpacing
            totalWidth = max(totalWidth, curX - horizontalSpacing)
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: min(maxWidth, totalWidth), height: curY + rowHeight)
    }

    nonisolated func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var curX = bounds.minX
        var curY = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if curX > bounds.minX && curX + size.width > bounds.maxX {
                curY += rowHeight + verticalSpacing
                curX = bounds.minX
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: curX, y: curY), proposal: ProposedViewSize(size))
            curX += size.width + horizontalSpacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

private struct WorkbenchCategoryChipButton: View {
    let item: CategoryChipItem
    let isSelected: Bool
    let isDark: Bool
    let onSelect: @MainActor @Sendable (ProbeCategoryFilter) -> Void

    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    nonisolated init(
        item: CategoryChipItem,
        isSelected: Bool,
        isDark: Bool,
        onSelect: @escaping @MainActor @Sendable (ProbeCategoryFilter) -> Void
    ) {
        self.item = item
        self.isSelected = isSelected
        self.isDark = isDark
        self.onSelect = onSelect
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)

        Button {
            HimalayaHaptics.snap()
            onSelect(item.id)
        } label: {
            HStack(spacing: 3) {
                Text(verbatim: item.title)
                    .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                Text(verbatim: "\(item.count)")
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .monospacedDigit()
                    .opacity(0.75)
            }
            .foregroundStyle(isSelected ? theme.accent : HimalayaColor.textSecondary(isDark))
            .lineLimit(1)
            .padding(.horizontal, 7)
            .frame(height: 24)
            .background(
                isSelected
                    ? theme.accent.opacity(isDark ? 0.16 : 0.11)
                    : (isHovered ? HimalayaColor.hoverNeutral(isDark) : Color.clear),
                in: shape
            )
            .overlay(
                ZStack {
                    shape.strokeBorder(
                        isSelected ? theme.accent.opacity(0.32) : Color.clear,
                        lineWidth: 1
                    )
                    HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused)
                }
            )
            .frame(minHeight: 30)
            .contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .focusEffectDisabled()
        .focused($isFocused)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isSelected)
        .onHover { isHovered = $0 }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }
}

private struct InlineLinkActionButton: View {
    let title: String
    let tint: Color
    let action: () -> Void

    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 5, style: .continuous)
        Button {
            HimalayaHaptics.snap()
            action()
        } label: {
            HStack(spacing: 3) {
                Text(title)
                    .font(.system(size: 11.5, weight: .semibold))
                    .underline()
                HimalayaIcon("arrow.up.right", size: 10)
            }
            .foregroundStyle(tint)
            .padding(.horizontal, 6)
            .frame(minHeight: 28)
            .overlay(HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .focused($isFocused)
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }
}

// MARK: - Pure SwiftUI Nonisolated Mini Sparkline (Zero Canvas)

private struct MiniSparklineView: View {
    let values: [Int?]
    let status: ProbeTargetStatus?
    let isDark: Bool

    var body: some View {
        let valid = values.compactMap { $0 }
        let strokeColor: Color = switch status {
        case .ok: HimalayaColor.statusGreen(isDark)
        case .highLatency: HimalayaColor.statusAmber(isDark)
        case .restricted, .unreachable: HimalayaColor.statusRed(isDark)
        case .none: HimalayaColor.textTertiary(isDark)
        }

        GeometryReader { proxy in
            let w = max(1, proxy.size.width)
            let h = max(1, proxy.size.height)

            if valid.isEmpty {
                SparklineBaselineShape()
                    .stroke(
                        status == nil ? HimalayaColor.borderControl(isDark) : HimalayaColor.statusRed(isDark),
                        style: StrokeStyle(lineWidth: 1.3, dash: [2.5, 2])
                    )
            } else if valid.count == 1 {
                ZStack {
                    SparklineSingleLeadShape()
                        .stroke(strokeColor.opacity(0.35), style: StrokeStyle(lineWidth: 1.2, dash: [2, 2.5]))
                    Circle()
                        .fill(strokeColor.opacity(0.18))
                        .frame(width: 8, height: 8)
                        .position(x: w - 5, y: h / 2.0)
                    Circle()
                        .fill(strokeColor)
                        .frame(width: 4, height: 4)
                        .position(x: w - 5, y: h / 2.0)
                }
            } else {
                let maxV = Double(max(200, valid.max() ?? 200))
                let minV = Double(valid.min() ?? 0) * 0.78
                let span = max(20.0, maxV - minV)
                let normalized: [CGFloat?] = values.map { val in
                    guard let val else { return nil }
                    return CGFloat(min(max((Double(val) - minV) / span, 0.05), 1.0))
                }
                ZStack {
                    SparklineCurveShape(normalized: normalized)
                        .stroke(strokeColor, style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                    SparklineFailTicksShape(values: values)
                        .fill(HimalayaColor.statusRed(isDark))
                }
            }
        }
    }
}

private struct SparklineBaselineShape: Shape {
    nonisolated func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX + 2, y: rect.midY))
        path.addLine(to: CGPoint(x: rect.maxX - 2, y: rect.midY))
        return path
    }
}

private struct SparklineSingleLeadShape: Shape {
    nonisolated func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX + 2, y: rect.midY))
        path.addLine(to: CGPoint(x: max(rect.minX + 2, rect.maxX - 8), y: rect.midY))
        return path
    }
}

private struct SparklineCurveShape: Shape {
    let normalized: [CGFloat?]

    nonisolated func path(in rect: CGRect) -> Path {
        var path = Path()
        let count = normalized.count
        guard count >= 2, rect.width > 4, rect.height > 4 else { return path }
        let usableW = rect.width - 4
        let usableH = rect.height - 4
        var inRun = false

        for idx in 0..<count {
            guard let h = normalized[idx] else {
                inRun = false
                continue
            }
            let x = rect.minX + 2 + (CGFloat(idx) / CGFloat(count - 1)) * usableW
            let y = rect.maxY - 2 - h * usableH
            let pt = CGPoint(x: x, y: y)
            if !inRun {
                path.move(to: pt)
                inRun = true
            } else {
                path.addLine(to: pt)
            }
        }
        return path
    }
}

private struct SparklineFailTicksShape: Shape {
    let values: [Int?]

    nonisolated func path(in rect: CGRect) -> Path {
        var path = Path()
        let count = values.count
        guard count >= 2, rect.width > 4 else { return path }
        let usableW = rect.width - 4

        for idx in 0..<count where values[idx] == nil {
            let x = rect.minX + 2 + (CGFloat(idx) / CGFloat(count - 1)) * usableW
            path.addRoundedRect(
                in: CGRect(x: x - 1, y: rect.maxY - 5, width: 2, height: 4.5),
                cornerSize: CGSize(width: 1, height: 1)
            )
        }
        return path
    }
}

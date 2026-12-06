import AppKit
import HimalayaCore
import HimalayaDesign
import SwiftUI

// MARK: - Responsive Layout Tier (520pt Breakpoint + 7pt Hysteresis, Explicit Total Enum)

private enum RidgelineLayoutTier: Equatable, Sendable {
    case unmeasured
    case wide
    case narrow

    /// Content-column width breakpoint (corresponds to ~760pt window with expanded sidebar
    /// or ~590pt window with collapsed sidebar) so desktop windows keep the right-rail action spine.
    static let breakpoint: CGFloat = 520
    static let hysteresisHalfBand: CGFloat = 7

    var isNarrow: Bool {
        self == .narrow
    }

    static func next(from current: RidgelineLayoutTier, width: CGFloat) -> RidgelineLayoutTier {
        guard width.isFinite, width > 0 else { return current }
        switch current {
        case .unmeasured:
            return width < breakpoint ? .narrow : .wide
        case .wide:
            return width < (breakpoint - hysteresisHalfBand) ? .narrow : .wide
        case .narrow:
            return width >= (breakpoint + hysteresisHalfBand) ? .wide : .narrow
        }
    }
}

// MARK: - Root Tab 01 · Unified Concentric Connectivity Workbench

/// Tab 01 · Connectivity Workbench (Unified Concentric Card Language).
///
/// Architectural Parity with Usage and Tab 03 (`ProxyLeakSentinelCardView`):
/// - Card 1 (`ConcentricCard`): Unified Hero + Latency Trend Chart containing:
///   - Tier 1: `RidgelineHeroStageView` with subtle inner radial posture wash, 34pt tabular mono
///     latency, single non-duplicated posture headline, 600ms non-blocking Hitstop ✓, quiet
///     single-line telemetry caption, Coyote-time `?` methodology popover, and width-locked actions.
///   - Hairline divider (`HimalayaRowDivider`) separating Hero posture from the trend horizon.
///   - Tier 2: Full-width breathing `ProxyLatencyTrendChartView` with 2-layer `Equatable` static plot
///     and dedicated right-gutter P95 annotation (zero hover path recompute, zero curve collision).
/// - Card 2 (`ConcentricCard`): Single quiet elevated Node Ledger (`LazyVStack`) with conditional
///   category filters (only when >= 6 endpoints & >= 2 non-empty categories) and 120ms Coyote-time
///   trailing quick actions (`重测` / `追踪 ↗`).
///
/// 100x Performance & Observation Isolation:
/// Reads ONLY `sentinel.connectivitySnapshot` (equality-guarded in `ProxySentinelViewModel`) and
/// projects independent `Equatable` sub-snapshots to Tier 1, Tier 2, and Tier 3 rows.
internal struct ProxyAIServicesCardView: View {
    @Bindable var sentinel: ProxySentinelViewModel
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var layoutTier: RidgelineLayoutTier = .unmeasured
    @State private var confirmedTargetIDs: Set<String> = []
    @State private var confirmTasks: [String: Task<Void, Never>] = [:]
    @State private var previousProbingIDs: Set<String> = []

    var body: some View {
        let snapshot = sentinel.connectivitySnapshot
        let isDark = colorScheme == .dark
        let isNarrow = layoutTier.isNarrow
        let selectedID = snapshot.selectedMetrics?.target.id

        VStack(alignment: .leading, spacing: 18) {
            // TIER 1 + TIER 2 · Unified Hero Posture & Latency Trend ConcentricCard
            ConcentricCard {
                if let activeMetrics = snapshot.selectedMetrics {
                    VStack(alignment: .leading, spacing: 14) {
                        RidgelineHeroStageView(
                            data: RidgelineHeroData(
                                metrics: activeMetrics,
                                isProbing: snapshot.selectedTargetIsProbing,
                                isConfirmed: confirmedTargetIDs.contains(activeMetrics.target.id) && !snapshot.selectedTargetIsProbing,
                                isNarrow: isNarrow,
                                isDark: isDark,
                                l10n: l10n
                            ),
                            onReprobe: {
                                sentinel.reprobeSingleTarget(id: activeMetrics.target.id)
                            },
                            onOpenRouteTab: {
                                openRoutePath(for: activeMetrics.target.id)
                            }
                        )
                        .equatable()

                        HimalayaRowDivider()

                        ProxyLatencyTrendChartView(
                            metrics: activeMetrics,
                            selectedRange: snapshot.selectedRange,
                            l10n: l10n,
                            onSelectRange: { range in
                                sentinel.selectedTimeRange = range
                            }
                        )
                        .padding(.horizontal, 4)
                        .padding(.bottom, 2)
                    }
                } else {
                    Text(l10n.sentinelNoTargetsInCategory)
                        .font(.system(size: 13))
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 20)
                        .padding(.horizontal, 6)
                }
            }

            // TIER 3 · Single Quiet Elevated Node Ledger (Equilibrium for 2 or 20+ Endpoints)
            RidgelineNodeLedgerView(
                data: RidgelineLedgerData(
                    rows: snapshot.rows,
                    totalEnabledCount: snapshot.totalEnabledCount,
                    showCategoryFilters: snapshot.showCategoryFilters,
                    categoryChips: snapshot.categoryChips,
                    selectedCategory: snapshot.selectedCategory,
                    confirmedTargetIDs: confirmedTargetIDs,
                    isNarrow: isNarrow,
                    isDark: isDark,
                    l10n: l10n
                ),
                onSelectTarget: { id in
                    sentinel.selectedTargetID = id
                },
                onReprobeTarget: { id in
                    sentinel.reprobeSingleTarget(id: id)
                },
                onTraceTarget: { id in
                    openRoutePath(for: id)
                },
                onSelectCategory: { filter in
                    sentinel.selectedCategory = filter
                },
                onManageTargets: {
                    sentinel.openTargetCatalogSheet()
                }
            )
            .equatable()
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { width in
            let next = RidgelineLayoutTier.next(from: layoutTier, width: width)
            if layoutTier != next {
                layoutTier = next
            }
        }
        .onChange(of: snapshot.probingTargetIDs) { _, currentProbing in
            let finished = previousProbingIDs.subtracting(currentProbing)
            previousProbingIDs = currentProbing
            // Non-blocking 600ms Hitstop confirmation when single-target or staggered probes settle
            for id in finished {
                if snapshot.rows.first(where: { $0.id == id })?.latest != nil {
                    markTargetConfirmed(id)
                }
            }
        }
        .onDisappear {
            for (_, task) in confirmTasks { task.cancel() }
            confirmTasks.removeAll()
            confirmedTargetIDs.removeAll()
        }
        .onKeyPress(phases: .down) { keyPress in
            handleWorkbenchKeyPress(
                keyPress,
                rowIDs: snapshot.rows.map(\.id),
                selectedID: selectedID
            )
        }
    }

    private func openRoutePath(for targetID: String) {
        sentinel.routeTargetKind = .probeTarget(targetID)
        withAnimation(HimalayaMotion.fast(reduceMotion: reduceMotion)) {
            sentinel.activeSection = .routePath
        }
    }

    // MARK: - Keyboard Handling (HimalayaKeyboardSafety Gated)

    private func handleWorkbenchKeyPress(
        _ keyPress: KeyPress,
        rowIDs: [String],
        selectedID: String?
    ) -> KeyPress.Result {
        guard HimalayaKeyboardSafety.canHandleCustomKeyEvent() else {
            return .ignored
        }
        if NSApp?.keyWindow?.firstResponder is NSTextView {
            return .ignored
        }

        if keyPress.key == .downArrow, !rowIDs.isEmpty {
            let currentIdx = selectedID.flatMap { rowIDs.firstIndex(of: $0) } ?? -1
            let nextIdx = (currentIdx + 1) % rowIDs.count
            sentinel.selectedTargetID = rowIDs[nextIdx]
            HimalayaHaptics.snap()
            return .handled
        }

        if keyPress.key == .upArrow, !rowIDs.isEmpty {
            let currentIdx = selectedID.flatMap { rowIDs.firstIndex(of: $0) } ?? 0
            let prevIdx = (currentIdx - 1 + rowIDs.count) % rowIDs.count
            sentinel.selectedTargetID = rowIDs[prevIdx]
            HimalayaHaptics.snap()
            return .handled
        }

        let chars = keyPress.characters.lowercased()
        if chars == "r", let activeID = selectedID {
            sentinel.reprobeSingleTarget(id: activeID)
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
                try await Task.sleep(for: .milliseconds(600))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            confirmedTargetIDs.remove(id)
            confirmTasks.removeValue(forKey: id)
        }
    }
}

// MARK: - Tier 1: Borderless Open Sanctuary Hero Stage (Equatable)

private struct RidgelineHeroData: Sendable, Equatable {
    let metrics: ProxyTargetMetricsSnapshot
    let isProbing: Bool
    let isConfirmed: Bool
    let isNarrow: Bool
    let isDark: Bool
    let l10n: L10n
}

private struct RidgelineHeroStageView: View, Equatable {
    let data: RidgelineHeroData
    let onReprobe: () -> Void
    let onOpenRouteTab: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var reprobeRevealPhase: ProbingRevealPhase = .hidden
    @State private var reprobeRunCounter: UInt64 = 0

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.data == rhs.data
    }

    var body: some View {
        let isDark = data.isDark
        let latest = data.metrics.latest
        let status = latest?.status
        let dotColor = RidgelineStyle.statusColor(for: status, isDark: isDark)
        let badgeTone = RidgelineStyle.badgeTone(for: status)
        let statusCodeText = RidgelineStyle.statusCodeLabel(latest: latest, l10n: data.l10n)
        let heroText = RidgelineStyle.heroLatencyText(latest: latest, l10n: data.l10n)
        let heroColor: Color = (status == .ok || status == nil)
            ? HimalayaColor.textPrimary(isDark)
            : dotColor
        let postureText = RidgelineStyle.postureSentence(for: status, l10n: data.l10n)
        let showProbingText = data.isProbing && reprobeRevealPhase.isRevealed(for: reprobeRunCounter)
        let telemetryCaption = RidgelineStyle.telemetryCaption(metrics: data.metrics, l10n: data.l10n)

        VStack(alignment: .leading, spacing: 10) {
            if data.isNarrow {
                heroIdentityAndMetricBlock(
                    dotColor: dotColor,
                    badgeTone: badgeTone,
                    statusCodeText: statusCodeText,
                    heroText: heroText,
                    heroColor: heroColor,
                    postureText: postureText,
                    telemetryCaption: telemetryCaption,
                    isDark: isDark
                )
                heroActionsRow(showProbingText: showProbingText)
            } else {
                HStack(alignment: .bottom, spacing: 16) {
                    heroIdentityAndMetricBlock(
                        dotColor: dotColor,
                        badgeTone: badgeTone,
                        statusCodeText: statusCodeText,
                        heroText: heroText,
                        heroColor: heroColor,
                        postureText: postureText,
                        telemetryCaption: telemetryCaption,
                        isDark: isDark
                    )
                    .frame(maxWidth: .infinity, alignment: .leading)

                    heroActionsRow(showProbingText: showProbingText)
                }
            }
        }
        .padding(.horizontal, 6)
        .padding(.top, 6)
        .padding(.bottom, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            // Subtle inner posture ambient wash contained cleanly inside the ConcentricCard header
            if status != nil {
                RoundedRectangle(cornerRadius: HimalayaRadius.cardInner, style: .continuous)
                    .fill(
                        RadialGradient(
                            colors: [
                                dotColor.opacity(isDark ? 0.11 : 0.065),
                                Color.clear
                            ],
                            center: UnitPoint(x: 0.08, y: 0.35),
                            startRadius: 8,
                            endRadius: 240
                        )
                    )
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .onChange(of: data.isProbing) { _, probing in
            if probing {
                reprobeRunCounter &+= 1
                if reprobeRunCounter == 0 { reprobeRunCounter = 1 }
            } else {
                reprobeRevealPhase = .hidden
            }
        }
        .task(id: reprobeRunCounter) {
            guard data.isProbing, reprobeRunCounter != 0 else {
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
            if !Task.isCancelled && data.isProbing && reprobeRunCounter == currentID {
                reprobeRevealPhase = .revealed(taskID: currentID)
            }
        }
    }

    @ViewBuilder
    private func heroIdentityAndMetricBlock(
        dotColor: Color,
        badgeTone: HimalayaBadgeTone,
        statusCodeText: String,
        heroText: String,
        heroColor: Color,
        postureText: String,
        telemetryCaption: String,
        isDark: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            // Line 1: Identity + HTTP Badge + Host + Progressive Disclosure (?)
            HStack(spacing: 8) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 9, height: 9)

                Text(verbatim: data.metrics.target.name)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                    .lineLimit(1)

                HimalayaBadge(statusCodeText, tone: badgeTone, monospaced: true)

                if !data.isNarrow {
                    Text(verbatim: data.metrics.target.hostLabel)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(HimalayaColor.textTertiary(isDark))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                HimalayaHelpPopoverTrigger(
                    accessibilityLabel: data.l10n.sentinelMetricsHelpLabel,
                    helpText: data.l10n.sentinelMetricsHelpLabel,
                    arrowEdge: .bottom
                ) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(data.l10n.sentinelMetricsHelpTitle)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(HimalayaColor.textPrimary(isDark))
                        Text(data.l10n.sentinelMetricsHelpBody)
                            .font(.system(size: 12))
                            .foregroundStyle(HimalayaColor.textSecondary(isDark))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(14)
                    .frame(width: 286, alignment: .leading)
                }
            }

            // Line 2: 34pt Hero Metric + Non-blocking 600ms Hitstop ✓ + Single Posture Headline
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                HStack(spacing: 6) {
                    Text(verbatim: heroText)
                        .font(.system(size: data.isNarrow ? 28 : 34, weight: .semibold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(heroColor)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)

                    if data.isConfirmed {
                        HimalayaIcon("checkmark.circle.fill", size: 15)
                            .foregroundStyle(HimalayaColor.statusGreen(isDark))
                            .transition(.opacity.combined(with: .scale(scale: 0.85)))
                            .accessibilityHidden(true)
                    }
                }
                .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: data.isConfirmed)

                Text(postureText)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(
                        data.metrics.latest?.status == .ok
                            ? HimalayaColor.textSecondary(isDark)
                            : dotColor
                    )
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            // Line 3: Quiet Single-Line Telemetry Caption (Replaces cramped 5-column divider grid)
            Text(verbatim: telemetryCaption)
                .font(.system(size: 12, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(HimalayaColor.textSecondary(isDark))
                .lineLimit(data.isNarrow ? 2 : 1)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private func heroActionsRow(showProbingText: Bool) -> some View {
        HStack(spacing: 8) {
            SingleReprobeActionButton(
                idleLabel: data.l10n.sentinelReprobeSingleShort,
                probingLabel: data.l10n.sentinelSweepingShort,
                confirmedLabel: data.l10n.sentinelReprobeCompletedShort,
                isProbing: showProbingText,
                isConfirmed: data.isConfirmed,
                helpText: data.l10n.sentinelReprobeServiceHelp,
                action: onReprobe
            )

            HimalayaSecondaryButton(
                data.l10n.sentinelTabRoutePath,
                systemImage: "arrow.up.right"
            ) {
                onOpenRouteTab()
            }
            .help(data.l10n.sentinelOpenRouteForTargetHelp(data.metrics.target.name))
        }
    }
}

// MARK: - Tier 3: Quiet Elevated Node Ledger (Equatable + LazyVStack + 120ms Coyote Time)

private struct RidgelineLedgerData: Sendable, Equatable {
    let rows: [ConnectivityTargetRowSnapshot]
    let totalEnabledCount: Int
    let showCategoryFilters: Bool
    let categoryChips: [ConnectivityCategoryChipSnapshot]
    let selectedCategory: ProbeCategoryFilter
    let confirmedTargetIDs: Set<String>
    let isNarrow: Bool
    let isDark: Bool
    let l10n: L10n
}

private struct RidgelineNodeLedgerView: View, Equatable {
    let data: RidgelineLedgerData
    let onSelectTarget: @MainActor @Sendable (String) -> Void
    let onReprobeTarget: @MainActor @Sendable (String) -> Void
    let onTraceTarget: @MainActor @Sendable (String) -> Void
    let onSelectCategory: @MainActor @Sendable (ProbeCategoryFilter) -> Void
    let onManageTargets: () -> Void

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.data == rhs.data
    }

    var body: some View {
        let isDark = data.isDark
        let cardL10n = data.l10n
        let confirmed = data.confirmedTargetIDs
        let isNarrow = data.isNarrow
        let selectTarget = onSelectTarget
        let reprobeTarget = onReprobeTarget
        let traceTarget = onTraceTarget
        let selectCategory = onSelectCategory
        let currentCategory = data.selectedCategory

        ConcentricCard {
            VStack(alignment: .leading, spacing: 10) {
                // Header: Quiet neutral title + count (zero red alarm pill!) + conditional filters + Manage button
                HStack(spacing: 8) {
                    Text(cardL10n.sentinelNodesLedgerTitle)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                        .lineLimit(1)
                        .padding(.leading, 4)

                    Text(verbatim: "\(data.totalEnabledCount)")
                        .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(HimalayaColor.textTertiary(isDark))

                    Spacer(minLength: 6)

                    CompactManageTargetsButton(
                        title: cardL10n.sentinelManageTargets,
                        helpText: cardL10n.sentinelManageTargetsHelp,
                        action: onManageTargets
                    )
                }

                // Progressive Disclosure: Category filter chips appear ONLY when >= 6 endpoints & >= 2 non-empty categories
                if data.showCategoryFilters {
                    WorkbenchChipFlowLayout(horizontalSpacing: 4, verticalSpacing: 4) {
                        ForEach(data.categoryChips) { @Sendable chip in
                            WorkbenchCategoryChipButton(
                                chip: chip,
                                title: cardL10n.sentinelCategoryFilterTitle(chip.id),
                                isSelected: currentCategory == chip.id,
                                isDark: isDark,
                                onSelect: selectCategory
                            )
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                HimalayaRowDivider()

                if data.rows.isEmpty {
                    Text(cardL10n.sentinelNoTargetsInCategory)
                        .font(.system(size: 12))
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 16)
                        .padding(.horizontal, 6)
                } else {
                    LazyVStack(spacing: 3) {
                        ForEach(data.rows) { @Sendable row in
                            RidgelineNodeRowView(
                                row: row,
                                isConfirmed: confirmed.contains(row.id) && !row.isProbing,
                                isNarrow: isNarrow,
                                isDark: isDark,
                                l10n: cardL10n,
                                onSelect: selectTarget,
                                onReprobe: reprobeTarget,
                                onTrace: traceTarget
                            )
                            .equatable()
                        }
                    }
                }
            }
        }
    }
}

// MARK: - Equatable Ledger Row (120ms Coyote-Time Hover Actions + Precomputed Sparkline)

private struct RidgelineNodeRowView: View, Equatable {
    let row: ConnectivityTargetRowSnapshot
    let isConfirmed: Bool
    let isNarrow: Bool
    let isDark: Bool
    let l10n: L10n
    let onSelect: @MainActor @Sendable (String) -> Void
    let onReprobe: @MainActor @Sendable (String) -> Void
    let onTrace: @MainActor @Sendable (String) -> Void

    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var hoverActionMachine = CoyoteHoverActionMachine()
    @State private var coyoteDismissTask: Task<Void, Never>? = nil
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    nonisolated init(
        row: ConnectivityTargetRowSnapshot,
        isConfirmed: Bool,
        isNarrow: Bool,
        isDark: Bool,
        l10n: L10n,
        onSelect: @escaping @MainActor @Sendable (String) -> Void,
        onReprobe: @escaping @MainActor @Sendable (String) -> Void,
        onTrace: @escaping @MainActor @Sendable (String) -> Void
    ) {
        self.row = row
        self.isConfirmed = isConfirmed
        self.isNarrow = isNarrow
        self.isDark = isDark
        self.l10n = l10n
        self.onSelect = onSelect
        self.onReprobe = onReprobe
        self.onTrace = onTrace
    }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.row == rhs.row
            && lhs.isConfirmed == rhs.isConfirmed
            && lhs.isNarrow == rhs.isNarrow
            && lhs.isDark == rhs.isDark
            && lhs.l10n == rhs.l10n
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        let latest = row.latest
        let dotColor = RidgelineStyle.statusColor(for: latest?.status, isDark: isDark)
        let latencyText = RidgelineStyle.formattedRowLatency(latest: latest, l10n: l10n)
        let latencyColor: Color = (latest?.status == .ok || latest == nil)
            ? HimalayaColor.textPrimary(isDark)
            : dotColor

        HStack(spacing: 10) {
            Button {
                HimalayaHaptics.snap()
                onSelect(row.id)
            } label: {
                HStack(spacing: 10) {
                    Circle()
                        .fill(dotColor)
                        .frame(width: 7.5, height: 7.5)

                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(verbatim: row.target.name)
                            .font(.system(size: 13, weight: row.isSelected ? .semibold : .medium))
                            .foregroundStyle(HimalayaColor.textPrimary(isDark))
                            .lineLimit(1)
                            .truncationMode(.tail)

                        if !isNarrow {
                            Text(verbatim: row.target.hostLabel)
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(minHeight: HimalayaHitTarget.minimum)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .focused($isFocused)
            .onChange(of: isFocused) { _, focused in
                isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
            }

            HStack(spacing: 10) {
                if !isNarrow {
                    MiniSparklineView(
                        values: row.sparklineValues,
                        status: latest?.status,
                        isDark: isDark
                    )
                    .equatable()
                    .frame(width: 58, height: 18)
                    .accessibilityHidden(true)

                    // 120ms Coyote-time trailing quick actions (zero layout shift: always occupies fixed slot)
                    HStack(spacing: 4) {
                        RowQuickActionButton(
                            title: l10n.sentinelRowReprobeShort,
                            helpText: l10n.sentinelReprobeServiceHelp,
                            isDark: isDark
                        ) {
                            onReprobe(row.id)
                        }

                        RowQuickActionButton(
                            title: "\(l10n.sentinelRowTraceShort) ↗",
                            helpText: l10n.sentinelOpenRouteForTargetHelp(row.target.name),
                            isDark: isDark
                        ) {
                            onTrace(row.id)
                        }
                    }
                    .opacity(hoverActionMachine.showQuickActions ? 1.0 : 0.0)
                    .allowsHitTesting(hoverActionMachine.showQuickActions)
                    .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: hoverActionMachine.showQuickActions)
                }

                HStack(spacing: 4) {
                    if isConfirmed {
                        HimalayaIcon("checkmark", size: 10.5)
                            .foregroundStyle(HimalayaColor.statusGreen(isDark))
                            .accessibilityHidden(true)
                    }
                    Text(verbatim: latencyText)
                        .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(latencyColor)
                        .opacity(row.isProbing ? 0.42 : 1.0)
                        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: row.isProbing)
                        .lineLimit(1)
                }
                .frame(width: 68, alignment: .trailing)
            }
        }
        .padding(.horizontal, 12)
        .background(
            row.isSelected
                ? theme.accent.opacity(isDark ? 0.14 : 0.08)
                : (hoverActionMachine.isHovered ? HimalayaColor.hoverNeutral(isDark) : Color.clear),
            in: shape
        )
        .overlay(
            ZStack {
                shape.strokeBorder(
                    row.isSelected ? theme.accent.opacity(0.34) : Color.clear,
                    lineWidth: 1
                )
                HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused)
            }
        )
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: row.isSelected)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: hoverActionMachine.isHovered)
        .onHover { hovering in
            applyCoyoteHoverEffects(
                hoverActionMachine.transition(hovering ? .hoverEntered : .hoverExited)
            )
        }
        .onDisappear {
            applyCoyoteHoverEffects(hoverActionMachine.transition(.disappear))
        }
    }

    private func applyCoyoteHoverEffects(_ effects: [CoyoteHoverActionMachine.Effect]) {
        for effect in effects {
            switch effect {
            case .cancelGraceTimer:
                coyoteDismissTask?.cancel()
                coyoteDismissTask = nil

            case .scheduleGraceTimer(let generation, let delayMs):
                coyoteDismissTask?.cancel()
                coyoteDismissTask = Task { @MainActor in
                    do {
                        try await Task.sleep(for: .milliseconds(delayMs))
                    } catch {
                        return
                    }
                    guard !Task.isCancelled else { return }
                    coyoteDismissTask = nil
                    _ = hoverActionMachine.transition(.graceExpired(generation: generation))
                }
            }
        }
    }
}

private struct RowQuickActionButton: View {
    let title: String
    let helpText: String
    let isDark: Bool
    let action: () -> Void

    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)

        Button {
            HimalayaHaptics.tap()
            action()
        } label: {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(HimalayaColor.textSecondary(isDark))
                .padding(.horizontal, 7)
                .frame(height: 24)
                .background(
                    isHovered
                        ? HimalayaColor.controlSurfaceHover(isDark)
                        : HimalayaColor.controlSurface(isDark),
                    in: shape
                )
                .overlay(
                    ZStack {
                        shape.strokeBorder(HimalayaColor.borderSubtle(isDark), lineWidth: 1)
                        HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused)
                    }
                )
                .frame(minHeight: 30)
                .contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .focusEffectDisabled()
        .focused($isFocused)
        .help(helpText)
        .onHover { isHovered = $0 }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }
}

// MARK: - Formatting & Semantic Style Helpers

private enum RidgelineStyle {
    static func statusColor(for status: ProbeTargetStatus?, isDark: Bool) -> Color {
        switch status {
        case .ok: return HimalayaColor.statusGreen(isDark)
        case .highLatency: return HimalayaColor.statusAmber(isDark)
        case .restricted, .unreachable: return HimalayaColor.statusRed(isDark)
        case .none: return HimalayaColor.textTertiary(isDark)
        }
    }

    static func badgeTone(for status: ProbeTargetStatus?) -> HimalayaBadgeTone {
        switch status {
        case .ok: return .green
        case .highLatency: return .amber
        case .restricted, .unreachable: return .red
        case .none: return .neutral
        }
    }

    static func statusCodeLabel(latest: ProbeTargetSample?, l10n: L10n) -> String {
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

    static func heroLatencyText(latest: ProbeTargetSample?, l10n: L10n) -> String {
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

    static func formattedRowLatency(latest: ProbeTargetSample?, l10n: L10n) -> String {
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

    static func postureSentence(for status: ProbeTargetStatus?, l10n: L10n) -> String {
        switch status {
        case .ok:
            return l10n.sentinelPostureSmooth
        case .highLatency:
            return l10n.sentinelAlertBannerTitle(for: .highLatency)
        case .restricted:
            return l10n.sentinelAnomalyHintRestricted
        case .unreachable:
            return l10n.sentinelAnomalyHintUnreachable
        case .none:
            return l10n.sentinelPostureUntested
        }
    }

    static func telemetryCaption(metrics: ProxyTargetMetricsSnapshot, l10n: L10n) -> String {
        let p50 = metrics.p50Ms.map { "\($0) ms" } ?? "—"
        let p95 = metrics.p95Ms.map { "\($0) ms" } ?? "—"
        let jitter = metrics.jitterMs.map { "±\($0) ms" } ?? "—"
        let uptime = metrics.uptimePercent.map { String(format: "%.0f%%", $0) } ?? "—"
        return "\(l10n.sentinelMetricP50) \(p50)  ·  \(l10n.sentinelMetricP95) \(p95)  ·  \(l10n.sentinelMetricJitter) \(jitter)  ·  \(l10n.sentinelMetricUptime) \(uptime)"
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

// MARK: - Compact Ledger Header Controls & Wrapping Category Flow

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
    let chip: ConnectivityCategoryChipSnapshot
    let title: String
    let isSelected: Bool
    let isDark: Bool
    let onSelect: @MainActor @Sendable (ProbeCategoryFilter) -> Void

    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    nonisolated init(
        chip: ConnectivityCategoryChipSnapshot,
        title: String,
        isSelected: Bool,
        isDark: Bool,
        onSelect: @escaping @MainActor @Sendable (ProbeCategoryFilter) -> Void
    ) {
        self.chip = chip
        self.title = title
        self.isSelected = isSelected
        self.isDark = isDark
        self.onSelect = onSelect
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)

        Button {
            HimalayaHaptics.snap()
            onSelect(chip.id)
        } label: {
            HStack(spacing: 3) {
                Text(verbatim: title)
                    .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                Text(verbatim: "\(chip.count)")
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

// MARK: - Equatable Pure SwiftUI Nonisolated Mini Sparkline (Zero Canvas)

private struct MiniSparklineView: View, Equatable {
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

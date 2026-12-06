import Foundation
import HimalayaCore
import HimalayaDesign
import SwiftUI

// MARK: - Explicit Keyboard Focus & Hover Coordinator (Zero Loose Booleans, DisplayLink-Safe)

private enum UsageRowFocusPhase: Equatable {
    case idle
    case keyboard
}

private enum UsageListHoverCoordinator {
    @MainActor
    static func handleHoverChange(
        id: String,
        hovering: Bool,
        interaction: Binding<UsageScatterInteractionMachine>,
        graceTimerTask: Binding<Task<Void, Never>?>
    ) {
        if hovering {
            apply(
                .pointerHovered(nearestID: id),
                interaction: interaction,
                graceTimerTask: graceTimerTask
            )
        } else if interaction.wrappedValue.hoveredPointID == id {
            apply(
                .pointerExited,
                interaction: interaction,
                graceTimerTask: graceTimerTask
            )
        }
    }

    @MainActor
    static func apply(
        _ event: UsageScatterInteractionMachine.Event,
        interaction: Binding<UsageScatterInteractionMachine>,
        graceTimerTask: Binding<Task<Void, Never>?>
    ) {
        var machine = interaction.wrappedValue
        let effects = machine.transition(event)
        interaction.wrappedValue = machine

        for effect in effects {
            switch effect {
            case .none, .openTarget:
                break
            case .cancelGraceTimer:
                graceTimerTask.wrappedValue?.cancel()
                graceTimerTask.wrappedValue = nil
            case .scheduleGraceTimer(let generation):
                graceTimerTask.wrappedValue?.cancel()
                graceTimerTask.wrappedValue = Task { @MainActor in
                    do {
                        try await Task.sleep(for: .milliseconds(PopoverHoverPhase.hoverCloseGraceMs))
                    } catch {
                        return
                    }
                    guard !Task.isCancelled else { return }
                    apply(
                        .graceTimerFired(generation: generation),
                        interaction: interaction,
                        graceTimerTask: graceTimerTask
                    )
                }
            }
        }
    }
}

// MARK: - Atelier 4-Lens Attribution Panel Content (Projects | Models | Effort | Clients)

/// Refined single-line + light-subtitle 4-lens attribution list rendered inside the right card
/// of `UsageExploreAttributionGridView`.
/// Hover highlight is isolated in local `@State` (`UsageScatterInteractionMachine`, 120ms Coyote time)
/// with zero bare hover booleans and zero writes to `@Observable UsageViewModel`.
internal struct UsageAttributionPanelContentView: View {
    @Bindable var viewModel: UsageViewModel
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var interaction: UsageScatterInteractionMachine = UsageScatterInteractionMachine()
    @State private var graceTimerTask: Task<Void, Never>? = nil

    private static let topDriverHoverID = "__usage_attribution_top_driver__"

    var body: some View {
        let isDark = colorScheme == .dark
        let accent = theme.accent
        let reduce = reduceMotion
        let lens = viewModel.attributionLens
        let hasMetadata = viewModel.hasConversationMetadata
        let topDriver = hasMetadata ? viewModel.attributionTopDriverSnapshot(l10n: l10n) : nil
        let rows = buildCompactRows(for: lens, hasMetadata: hasMetadata)
        let emptyTitle = emptyStateTitle(for: lens)
        let activeHoverID = interaction.activePointID
        let onHoverItem = makeHoverAction()
        let onSelectAction = makeRowAction()

        VStack(alignment: .leading, spacing: 12) {
            if let driver = topDriver {
                let topDriverID = Self.topDriverHoverID
                UsageAttributionTopDriverBannerView(
                    driver: driver,
                    l10n: l10n,
                    isDark: isDark,
                    accent: accent,
                    isHovered: activeHoverID == topDriverID,
                    reduceMotion: reduce,
                    onHoverChanged: { hovered in
                        onHoverItem(topDriverID, hovered)
                    },
                    onOpen: {
                        HimalayaHaptics.snap()
                        viewModel.pushSessionDetail(driver.rootConversationID)
                    }
                )
            }

            if rows.isEmpty {
                HimalayaEmptyStateView(
                    kind: .initial,
                    title: emptyTitle
                ) {
                    UsageModuleMark(size: 20, isSelected: false)
                }
                .frame(maxWidth: .infinity, minHeight: 160)
            } else {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(rows) { @Sendable item in
                        UsageAttributionCompactRowView(
                            item: item,
                            isHovered: activeHoverID == item.id,
                            isDark: isDark,
                            accent: accent,
                            reduceMotion: reduce,
                            onHoverItem: onHoverItem,
                            onSelect: onSelectAction
                        )
                        .equatable()
                    }
                }
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .onChange(of: lens) { _, _ in
            UsageListHoverCoordinator.apply(
                .reset,
                interaction: $interaction,
                graceTimerTask: $graceTimerTask
            )
        }
        .onChange(of: viewModel.rowDataRevision) { _, _ in
            var validIDs = Set(rows.map(\.id))
            if topDriver != nil {
                validIDs.insert(Self.topDriverHoverID)
            }
            UsageListHoverCoordinator.apply(
                .reconcilePoints(validIDs: validIDs),
                interaction: $interaction,
                graceTimerTask: $graceTimerTask
            )
        }
        .onDisappear {
            graceTimerTask?.cancel()
            graceTimerTask = nil
        }
    }

    private func makeHoverAction() -> @MainActor @Sendable (String, Bool) -> Void {
        let interactionBinding = $interaction
        let graceTaskBinding = $graceTimerTask
        return { @MainActor id, hovering in
            UsageListHoverCoordinator.handleHoverChange(
                id: id,
                hovering: hovering,
                interaction: interactionBinding,
                graceTimerTask: graceTaskBinding
            )
        }
    }

    private func makeRowAction() -> @MainActor @Sendable (UsageAttributionRowAction) -> Void {
        let vm = viewModel
        return { @MainActor action in
            HimalayaHaptics.snap()
            switch action {
            case .workspaceSessions(let workspaceID):
                vm.inspectWorkspaceSessions(workspaceID)
            case .offlineWorkspaceRequests:
                vm.selectActiveTab(.requests)
            case .attributionFilter(let filter):
                vm.drillIntoAttributionRequests(filter)
            }
        }
    }

    // MARK: - Row Projection (C7 / C8 / B7)

    private func emptyStateTitle(for lens: UsageAttributionLens) -> String {
        switch lens {
        case .workspaces: return l10n.usageEmptyWorkspaces
        case .models: return l10n.usageEmptyWindow
        case .effortTiers: return l10n.usageEmptyEffortTiers
        case .clientSurfaces: return l10n.usageEmptyClientSurfaces
        }
    }

    private func buildCompactRows(
        for lens: UsageAttributionLens,
        hasMetadata: Bool
    ) -> [UsageAttributionCompactRowItem] {
        let hasPricedData = viewModel.heroMetrics.hasPricedData

        switch lens {
        case .workspaces:
            let snapshots = viewModel.workspaceRowSnapshots(l10n: l10n)
            var byID: [String: UsageWorkspaceSummary] = [:]
            byID.reserveCapacity(viewModel.snapshot.workspaces.count)
            for ws in viewModel.snapshot.workspaces {
                byID[ws.workspaceID] = ws
            }
            return snapshots.map { row in
                let raw = byID[row.workspaceID]
                let unpricedCount = raw?.unpricedRequestCount ?? 0
                let isCompletelyUnpriced = !hasPricedData || (raw != nil && raw?.pricedRequestCount == 0 && unpricedCount > 0)
                let title: String = (!hasMetadata && row.isUnassigned)
                    ? l10n.usageWorkspaceOfflineUnassigned
                    : row.displayTitle
                let subtitle = l10n.usageAttributionWorkspaceSubtitle(
                    sessions: raw?.sessionCount ?? 0,
                    requests: row.requestCountText,
                    longContextCount: row.longContextRequestCount,
                    unpricedCount: unpricedCount,
                    hasMetadata: hasMetadata
                )
                let action: UsageAttributionRowAction = hasMetadata
                    ? .workspaceSessions(row.workspaceID)
                    : .offlineWorkspaceRequests
                let helpText = hasMetadata
                    ? l10n.usageWorkspaceDrillDownHelp
                    : l10n.usageSessionsMetadataOfflineInspectRequests
                return UsageAttributionCompactRowItem(
                    id: "ws:\(row.workspaceID)",
                    title: title,
                    subtitle: subtitle,
                    costText: isCompletelyUnpriced ? "—" : row.costText,
                    isCostAmber: isCompletelyUnpriced,
                    isMutedTitle: row.isUnassigned || !hasMetadata,
                    sharePctText: isCompletelyUnpriced ? "—" : row.sharePctText,
                    clampedShare: isCompletelyUnpriced ? 0.0 : row.clampedShare,
                    helpText: helpText,
                    action: action,
                    showTopDivider: row.showTopDivider
                )
            }

        case .models:
            let snapshots = viewModel.rowSnapshots(l10n: l10n)
            var byID: [String: ModelUsageSummary] = [:]
            byID.reserveCapacity(viewModel.sortedModels.count)
            for model in viewModel.sortedModels {
                byID[model.canonicalFamilyID] = model
            }
            let totalWindowCost = UsageViewModel.decimalToDouble(viewModel.snapshot.totalCostUSD)
            let totalWindowTokens = Double(max(Int64(1), viewModel.heroMetrics.totalTokens))

            return snapshots.map { row in
                let raw = byID[row.id]
                let reqText = raw.map { UsageViewModel.formatExactInteger(Int64($0.requestCount)) } ?? row.requestsSubtitle
                let subtitle = l10n.usageAttributionModelSubtitle(
                    requests: reqText,
                    speedText: row.estimatedSpeedText,
                    hitPctText: row.cacheHitText,
                    isUnpriced: row.isUnpriced
                )
                let share: Double = {
                    guard let raw else { return 0.0 }
                    if hasPricedData && !row.isUnpriced, let cost = raw.totalCostUSD, totalWindowCost > 0 {
                        return min(max(UsageViewModel.decimalToDouble(cost) / totalWindowCost, 0.0), 1.0)
                    }
                    if row.isUnpriced {
                        return 0.0
                    }
                    return min(max(Double(raw.totalTokens) / totalWindowTokens, 0.0), 1.0)
                }()
                let sharePctText = row.isUnpriced ? "—" : UsageViewModel.formatWholePercent(share)
                return UsageAttributionCompactRowItem(
                    id: "model:\(row.id)",
                    title: row.displayName,
                    subtitle: subtitle,
                    costText: row.isUnpriced ? "—" : row.costText,
                    isCostAmber: row.isUnpriced,
                    isMutedTitle: row.isUnpriced,
                    sharePctText: sharePctText,
                    clampedShare: share,
                    helpText: l10n.usageAttributionDrillRequestsHelp,
                    action: .attributionFilter(.modelFamily(row.id)),
                    showTopDivider: row.showTopDivider
                )
            }

        case .effortTiers:
            let snapshots = viewModel.effortRowSnapshots(l10n: l10n)
            return snapshots.map { row in
                let title = row.tier == .standard ? l10n.usageEffortStandardUnspecified : row.displayTitle
                // C7 Fail-Closed: thinkingReportedRequestCount == 0 -> nil (renders "未上报字段")
                let thinkingPct: String? = row.thinkingReportedRequestCount > 0 ? row.thinkingShareText : nil
                let subtitle = l10n.usageAttributionEffortSubtitle(
                    requests: row.requestCountText,
                    thinkingPctText: thinkingPct
                )
                let isCostUnavailable = row.costText == "—"
                return UsageAttributionCompactRowItem(
                    id: "effort:\(row.tier.rawValue)",
                    title: title,
                    subtitle: subtitle,
                    costText: row.costText,
                    isCostAmber: isCostUnavailable,
                    isMutedTitle: row.tier == .standard,
                    sharePctText: row.sharePctText,
                    clampedShare: row.clampedShare,
                    helpText: l10n.usageAttributionDrillRequestsHelp,
                    action: .attributionFilter(.effortTier(row.tier)),
                    showTopDivider: row.showTopDivider
                )
            }

        case .clientSurfaces:
            let snapshots = viewModel.clientSurfaceRowSnapshots(l10n: l10n)
            var sessionCountBySurface: [UsageClientSurface: Int] = [:]
            sessionCountBySurface.reserveCapacity(viewModel.snapshot.clientSurfaces.count)
            for item in viewModel.snapshot.clientSurfaces {
                sessionCountBySurface[item.surface] = item.sessionCount
            }
            return snapshots.map { row in
                let subtitle = l10n.usageAttributionClientSubtitle(
                    requests: row.requestCountText,
                    sessions: sessionCountBySurface[row.surface] ?? 0,
                    subagents: row.subagentCount,
                    hasMetadata: hasMetadata
                )
                let isCostUnavailable = row.costText == "—"
                return UsageAttributionCompactRowItem(
                    id: "client:\(row.surface.rawValue)",
                    title: row.displayTitle,
                    subtitle: subtitle,
                    costText: row.costText,
                    isCostAmber: isCostUnavailable,
                    isMutedTitle: row.isUnknown,
                    sharePctText: row.sharePctText,
                    clampedShare: row.clampedShare,
                    helpText: l10n.usageAttributionDrillRequestsHelp,
                    action: .attributionFilter(.clientSurface(row.surface)),
                    showTopDivider: row.showTopDivider
                )
            }
        }
    }
}

private enum UsageAttributionRowAction: Sendable, Equatable {
    case workspaceSessions(String)
    case offlineWorkspaceRequests
    case attributionFilter(UsageRequestAttributionFilter)
}

private struct UsageAttributionCompactRowItem: Identifiable, Sendable, Equatable {
    let id: String
    let title: String
    let subtitle: String
    let costText: String
    let isCostAmber: Bool
    let isMutedTitle: Bool
    let sharePctText: String
    let clampedShare: Double
    let helpText: String
    let action: UsageAttributionRowAction
    let showTopDivider: Bool
}

private struct UsageAttributionTopDriverBannerView: View {
    let driver: UsageAttributionTopDriverSnapshot
    let l10n: L10n
    let isDark: Bool
    let accent: Color
    let isHovered: Bool
    let reduceMotion: Bool
    let onHoverChanged: @MainActor @Sendable (Bool) -> Void
    let onOpen: @MainActor @Sendable () -> Void

    @State private var focusPhase: UsageRowFocusPhase = .idle
    @FocusState private var isFocused: Bool

    nonisolated init(
        driver: UsageAttributionTopDriverSnapshot,
        l10n: L10n,
        isDark: Bool,
        accent: Color,
        isHovered: Bool,
        reduceMotion: Bool,
        onHoverChanged: @escaping @MainActor @Sendable (Bool) -> Void,
        onOpen: @escaping @MainActor @Sendable () -> Void
    ) {
        self.driver = driver
        self.l10n = l10n
        self.isDark = isDark
        self.accent = accent
        self.isHovered = isHovered
        self.reduceMotion = reduceMotion
        self.onHoverChanged = onHoverChanged
        self.onOpen = onOpen
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: HimalayaRadius.cardInner, style: .continuous)

        Button(action: onOpen) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: driver.title)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(HimalayaColor.textPrimary(isDark))
                        .lineLimit(1)
                        .truncationMode(.tail)

                    if let subagentNote = driver.subagentShareNote {
                        Text(verbatim: "\(l10n.usageAttributionTopDriverPrefix) · \(subagentNote)")
                            .font(.system(size: 10.5, weight: .regular))
                            .monospacedDigit()
                            .foregroundStyle(HimalayaColor.textTertiary(isDark))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                HStack(spacing: 4) {
                    Text(verbatim: driver.costText)
                        .font(.system(size: 12, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(driver.hasPricedData ? accent : HimalayaColor.statusAmber(isDark))
                        .lineLimit(1)

                    HimalayaIcon("arrow.right", size: 10)
                        .foregroundStyle(accent)
                        .accessibilityHidden(true)
                }
                .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(minHeight: HimalayaHitTarget.minimum)
            .background(
                isHovered ? HimalayaColor.hoverNeutral(isDark) : HimalayaColor.inputSurface(isDark),
                in: shape
            )
            .overlay(
                ZStack {
                    shape.strokeBorder(HimalayaColor.borderSubtle(isDark).opacity(0.65), lineWidth: 1)
                    HimalayaFocusRing(shape: shape, isVisible: focusPhase == .keyboard)
                }
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .focusEffectDisabled()
        .focused($isFocused)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isHovered)
        .help(l10n.usageAttributionTopDriverHelp)
        .accessibilityLabel("\(driver.title), \(driver.costText)")
        .onHover { hovering in
            onHoverChanged(hovering)
        }
        .onChange(of: isFocused) { _, focused in
            focusPhase = (focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()) ? .keyboard : .idle
        }
    }
}

private struct UsageAttributionCompactRowView: View, Equatable {
    let item: UsageAttributionCompactRowItem
    let isHovered: Bool
    let isDark: Bool
    let accent: Color
    let reduceMotion: Bool
    let onHoverItem: @MainActor @Sendable (String, Bool) -> Void
    let onSelect: @MainActor @Sendable (UsageAttributionRowAction) -> Void

    @State private var focusPhase: UsageRowFocusPhase = .idle
    @FocusState private var isFocused: Bool

    nonisolated init(
        item: UsageAttributionCompactRowItem,
        isHovered: Bool,
        isDark: Bool,
        accent: Color,
        reduceMotion: Bool,
        onHoverItem: @escaping @MainActor @Sendable (String, Bool) -> Void,
        onSelect: @escaping @MainActor @Sendable (UsageAttributionRowAction) -> Void
    ) {
        self.item = item
        self.isHovered = isHovered
        self.isDark = isDark
        self.accent = accent
        self.reduceMotion = reduceMotion
        self.onHoverItem = onHoverItem
        self.onSelect = onSelect
    }

    nonisolated static func == (lhs: UsageAttributionCompactRowView, rhs: UsageAttributionCompactRowView) -> Bool {
        lhs.item == rhs.item
            && lhs.isHovered == rhs.isHovered
            && lhs.isDark == rhs.isDark
            && lhs.reduceMotion == rhs.reduceMotion
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)

        VStack(alignment: .leading, spacing: 0) {
            if item.showTopDivider {
                HimalayaRowDivider()
            }

            Button {
                onSelect(item.action)
            } label: {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text(verbatim: item.title)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(
                                item.isMutedTitle
                                    ? HimalayaColor.textSecondary(isDark)
                                    : HimalayaColor.textPrimary(isDark)
                            )
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

                        Text(verbatim: item.costText)
                            .font(.system(size: 12.5, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(
                                item.isCostAmber
                                    ? HimalayaColor.statusAmber(isDark)
                                    : HimalayaColor.textPrimary(isDark)
                            )
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }

                    HStack(alignment: .center, spacing: 10) {
                        Text(verbatim: item.subtitle)
                            .font(.system(size: 11, weight: .regular))
                            .monospacedDigit()
                            .foregroundStyle(HimalayaColor.textSecondary(isDark))
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

                        HStack(spacing: 6) {
                            ZStack(alignment: .leading) {
                                Capsule(style: .circular)
                                    .fill(HimalayaColor.segmentedTrack(isDark))
                                    .frame(width: 48, height: 4)

                                if item.clampedShare > 0 {
                                    Capsule(style: .circular)
                                        .fill(item.isMutedTitle ? HimalayaColor.textTertiary(isDark) : accent)
                                        .frame(width: max(3, round(48 * item.clampedShare)), height: 4)
                                }
                            }

                            Text(verbatim: item.sharePctText)
                                .font(.system(size: 11, weight: .regular))
                                .monospacedDigit()
                                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                                .lineLimit(1)
                                .frame(width: 34, alignment: .trailing)
                        }
                        .fixedSize(horizontal: true, vertical: false)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 9)
                .frame(minHeight: 50)
                .background(isHovered ? HimalayaColor.hoverNeutral(isDark) : Color.clear, in: shape)
                .overlay(HimalayaFocusRing(shape: shape, isVisible: focusPhase == .keyboard))
                .contentShape(Rectangle())
            }
            .buttonStyle(HimalayaPressButtonStyle())
            .focusEffectDisabled()
            .focused($isFocused)
            .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isHovered)
            .help(item.helpText)
            .accessibilityLabel("\(item.title), \(item.costText), \(item.subtitle)")
            .onHover { hovering in
                onHoverItem(item.id, hovering)
            }
            .onChange(of: isFocused) { _, focused in
                focusPhase = (focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()) ? .keyboard : .idle
            }
        }
    }
}

// MARK: - Backward-Compatible Legacy Attribution Tables (Preserved for Pre-Step-2.D Compilation)

/// Pure SwiftUI project attribution list preserving legacy `UsageModuleView` call-site compatibility.
/// Hover highlight is driven by container-level `UsageScatterInteractionMachine` (zero loose booleans).
internal struct UsageWorkspacesTableSectionView: View {
    let rows: [UsageWorkspaceRowSnapshot]
    let hasPricedData: Bool
    let l10n: L10n
    let isDark: Bool
    let onSelectWorkspace: @MainActor @Sendable (String) -> Void

    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var rowLayout: UsageCompactRowLayoutMachine = .unmeasured
    @State private var interaction: UsageScatterInteractionMachine = UsageScatterInteractionMachine()
    @State private var graceTimerTask: Task<Void, Never>? = nil

    var body: some View {
        let compact = rowLayout.isCompact
        let drillHelp = l10n.usageWorkspaceDrillDownHelp
        let onSelect = onSelectWorkspace
        let activeHoverID = interaction.activePointID
        let accent = theme.accent
        let reduce = reduceMotion
        let onHoverItem = makeHoverAction()

        VStack(alignment: .leading, spacing: 0) {
            if rows.isEmpty {
                HimalayaEmptyStateView(
                    kind: .initial,
                    title: l10n.usageEmptyWorkspaces
                ) {
                    UsageModuleMark(size: 20, isSelected: false)
                }
            } else {
                headerRow(isCompact: compact)

                HimalayaRowDivider()

                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(rows) { @Sendable row in
                        UsageWorkspaceRowView(
                            row: row,
                            hasPricedData: hasPricedData,
                            isCompactWidth: compact,
                            isDark: isDark,
                            accent: accent,
                            isHovered: activeHoverID == row.id,
                            reduceMotion: reduce,
                            drillDownHelp: drillHelp,
                            onHoverItem: onHoverItem,
                            onSelect: onSelect
                        )
                        .equatable()
                    }
                }
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { width in
            guard width > 0 else { return }
            let nextLayout = UsageCompactRowLayoutMachine.next(from: rowLayout, width: Double(width))
            if rowLayout != nextLayout {
                rowLayout = nextLayout
            }
        }
        .onDisappear {
            graceTimerTask?.cancel()
            graceTimerTask = nil
        }
    }

    private func makeHoverAction() -> @MainActor @Sendable (String, Bool) -> Void {
        let interactionBinding = $interaction
        let graceTaskBinding = $graceTimerTask
        return { @MainActor id, hovering in
            UsageListHoverCoordinator.handleHoverChange(
                id: id,
                hovering: hovering,
                interaction: interactionBinding,
                graceTimerTask: graceTaskBinding
            )
        }
    }

    private func headerRow(isCompact: Bool) -> some View {
        HStack(spacing: 6) {
            Text(l10n.usageColWorkspace)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                .lineLimit(1)
                .frame(minWidth: 100, maxWidth: .infinity, alignment: .leading)

            if !isCompact {
                Text(l10n.usageColSessions)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    .lineLimit(1)
                    .frame(width: 56, alignment: .trailing)
            }

            Text(l10n.usageColCost)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                .lineLimit(1)
                .frame(width: 72, alignment: .trailing)

            Text(l10n.usageColShare)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                .lineLimit(1)
                .frame(width: 64, alignment: .trailing)

            if !isCompact {
                Text(l10n.usageColCacheNetSavings)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    .lineLimit(1)
                    .frame(width: 72, alignment: .trailing)
            }
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 6)
    }
}

private struct UsageWorkspaceRowView: View, Equatable {
    let row: UsageWorkspaceRowSnapshot
    let hasPricedData: Bool
    let isCompactWidth: Bool
    let isDark: Bool
    let accent: Color
    let isHovered: Bool
    let reduceMotion: Bool
    let drillDownHelp: String
    let onHoverItem: @MainActor @Sendable (String, Bool) -> Void
    let onSelect: @MainActor @Sendable (String) -> Void

    @State private var focusPhase: UsageRowFocusPhase = .idle
    @FocusState private var isFocused: Bool

    nonisolated init(
        row: UsageWorkspaceRowSnapshot,
        hasPricedData: Bool,
        isCompactWidth: Bool,
        isDark: Bool,
        accent: Color,
        isHovered: Bool,
        reduceMotion: Bool,
        drillDownHelp: String,
        onHoverItem: @escaping @MainActor @Sendable (String, Bool) -> Void,
        onSelect: @escaping @MainActor @Sendable (String) -> Void
    ) {
        self.row = row
        self.hasPricedData = hasPricedData
        self.isCompactWidth = isCompactWidth
        self.isDark = isDark
        self.accent = accent
        self.isHovered = isHovered
        self.reduceMotion = reduceMotion
        self.drillDownHelp = drillDownHelp
        self.onHoverItem = onHoverItem
        self.onSelect = onSelect
    }

    nonisolated static func == (lhs: UsageWorkspaceRowView, rhs: UsageWorkspaceRowView) -> Bool {
        lhs.row == rhs.row
            && lhs.hasPricedData == rhs.hasPricedData
            && lhs.isCompactWidth == rhs.isCompactWidth
            && lhs.isDark == rhs.isDark
            && lhs.isHovered == rhs.isHovered
            && lhs.reduceMotion == rhs.reduceMotion
            && lhs.drillDownHelp == rhs.drillDownHelp
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        let savingsColor: Color = switch row.savingsTone {
        case .positive: HimalayaColor.statusGreen(isDark)
        case .negative: HimalayaColor.statusRed(isDark)
        case .neutral, .unavailable: HimalayaColor.textTertiary(isDark)
        }

        VStack(alignment: .leading, spacing: 0) {
            if row.showTopDivider {
                HimalayaRowDivider()
            }

            Button {
                HimalayaHaptics.snap()
                onSelect(row.workspaceID)
            } label: {
                HStack(spacing: 6) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: row.displayTitle)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(
                                row.isUnassigned
                                    ? HimalayaColor.textTertiary(isDark)
                                    : HimalayaColor.textPrimary(isDark)
                            )
                            .lineLimit(1)
                            .truncationMode(.tail)

                        if let canonicalPath = row.canonicalPath, !canonicalPath.isEmpty {
                            Text(verbatim: canonicalPath)
                                .font(.system(size: 10.5, weight: .regular))
                                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                    .frame(minWidth: 100, maxWidth: .infinity, alignment: .leading)

                    if !isCompactWidth {
                        Text(verbatim: row.sessionCountText)
                            .font(.system(size: 11.5, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(HimalayaColor.textSecondary(isDark))
                            .lineLimit(1)
                            .frame(width: 56, alignment: .trailing)
                    }

                    Text(verbatim: row.costText)
                        .font(.system(size: 11.5, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(
                            row.isUnassigned
                                ? HimalayaColor.textTertiary(isDark)
                                : HimalayaColor.textPrimary(isDark)
                        )
                        .lineLimit(1)
                        .frame(width: 72, alignment: .trailing)

                    VStack(alignment: .trailing, spacing: 4) {
                        Text(verbatim: row.sharePctText)
                            .font(.system(size: 11.5, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(HimalayaColor.textSecondary(isDark))
                            .lineLimit(1)

                        ZStack(alignment: .leading) {
                            Capsule(style: .circular)
                                .fill(HimalayaColor.segmentedTrack(isDark))
                                .frame(width: 48, height: 3)

                            if hasPricedData && row.clampedShare > 0 {
                                Capsule(style: .circular)
                                    .fill(row.isUnassigned ? HimalayaColor.textTertiary(isDark) : accent)
                                    .frame(width: max(2, round(48 * row.clampedShare)), height: 3)
                            }
                        }
                    }
                    .frame(width: 64, alignment: .trailing)

                    if !isCompactWidth {
                        Text(verbatim: row.savingsText)
                            .font(.system(size: 11.5, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(savingsColor)
                            .lineLimit(1)
                            .frame(width: 72, alignment: .trailing)
                    }
                }
                .padding(.horizontal, 4)
                .padding(.vertical, 6)
                .frame(minHeight: 48)
                .background(isHovered ? HimalayaColor.hoverNeutral(isDark) : Color.clear, in: shape)
                .overlay(HimalayaFocusRing(shape: shape, isVisible: focusPhase == .keyboard))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .focused($isFocused)
            .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isHovered)
            .help(drillDownHelp)
            .accessibilityLabel("\(row.displayTitle), \(row.costText)")
            .onHover { hovering in
                onHoverItem(row.id, hovering)
            }
            .onChange(of: isFocused) { _, focused in
                focusPhase = (focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()) ? .keyboard : .idle
            }
        }
    }
}

// MARK: - Effort Tier Attribution Table (Backward-Compatible Legacy Wrapper)

internal struct UsageEffortTiersTableSectionView: View {
    let rows: [UsageEffortRowSnapshot]
    let hasPricedData: Bool
    let l10n: L10n
    let isDark: Bool
    let onSelectEffort: (@MainActor @Sendable (UsageEffortTier) -> Void)?

    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var rowLayout: UsageCompactRowLayoutMachine = .unmeasured
    @State private var interaction: UsageScatterInteractionMachine = UsageScatterInteractionMachine()
    @State private var graceTimerTask: Task<Void, Never>? = nil

    init(
        rows: [UsageEffortRowSnapshot],
        hasPricedData: Bool,
        l10n: L10n,
        isDark: Bool,
        onSelectEffort: (@MainActor @Sendable (UsageEffortTier) -> Void)? = nil
    ) {
        self.rows = rows
        self.hasPricedData = hasPricedData
        self.l10n = l10n
        self.isDark = isDark
        self.onSelectEffort = onSelectEffort
    }

    var body: some View {
        let compact = rowLayout.isCompact
        let activeHoverID = interaction.activePointID
        let accent = theme.accent
        let reduce = reduceMotion
        let onHoverItem = makeHoverAction()
        let onSelect = onSelectEffort

        VStack(alignment: .leading, spacing: 0) {
            if rows.isEmpty {
                HimalayaEmptyStateView(
                    kind: .initial,
                    title: l10n.usageEmptyEffortTiers
                ) {
                    UsageModuleMark(size: 20, isSelected: false)
                }
            } else {
                headerRow(isCompact: compact)

                HimalayaRowDivider()

                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(rows) { @Sendable row in
                        UsageEffortTierRowView(
                            row: row,
                            hasPricedData: hasPricedData,
                            isCompactWidth: compact,
                            isDark: isDark,
                            accent: accent,
                            isHovered: activeHoverID == row.id,
                            reduceMotion: reduce,
                            onHoverItem: onHoverItem,
                            onSelect: onSelect
                        )
                        .equatable()
                    }
                }
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { width in
            guard width > 0 else { return }
            let nextLayout = UsageCompactRowLayoutMachine.next(from: rowLayout, width: Double(width))
            if rowLayout != nextLayout {
                rowLayout = nextLayout
            }
        }
        .onDisappear {
            graceTimerTask?.cancel()
            graceTimerTask = nil
        }
    }

    private func makeHoverAction() -> @MainActor @Sendable (String, Bool) -> Void {
        let interactionBinding = $interaction
        let graceTaskBinding = $graceTimerTask
        return { @MainActor id, hovering in
            UsageListHoverCoordinator.handleHoverChange(
                id: id,
                hovering: hovering,
                interaction: interactionBinding,
                graceTimerTask: graceTaskBinding
            )
        }
    }

    private func headerRow(isCompact: Bool) -> some View {
        HStack(spacing: 6) {
            Text(l10n.usageColEffortTier)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                .lineLimit(1)
                .frame(minWidth: 100, maxWidth: .infinity, alignment: .leading)

            if !isCompact {
                Text(l10n.usageColRequests)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    .lineLimit(1)
                    .frame(width: 56, alignment: .trailing)
            }

            Text(l10n.usageColCost)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                .lineLimit(1)
                .frame(width: 72, alignment: .trailing)

            Text(l10n.usageColShare)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                .lineLimit(1)
                .frame(width: 64, alignment: .trailing)

            if !isCompact {
                Text(l10n.usageColThinkingShare)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    .lineLimit(1)
                    .frame(width: 56, alignment: .trailing)

                Text(l10n.usageColCacheNetSavings)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    .lineLimit(1)
                    .frame(width: 72, alignment: .trailing)
            }
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 6)
    }
}

private struct UsageEffortTierRowView: View, Equatable {
    let row: UsageEffortRowSnapshot
    let hasPricedData: Bool
    let isCompactWidth: Bool
    let isDark: Bool
    let accent: Color
    let isHovered: Bool
    let reduceMotion: Bool
    let onHoverItem: @MainActor @Sendable (String, Bool) -> Void
    let onSelect: (@MainActor @Sendable (UsageEffortTier) -> Void)?

    @State private var focusPhase: UsageRowFocusPhase = .idle
    @FocusState private var isFocused: Bool

    nonisolated init(
        row: UsageEffortRowSnapshot,
        hasPricedData: Bool,
        isCompactWidth: Bool,
        isDark: Bool,
        accent: Color,
        isHovered: Bool,
        reduceMotion: Bool,
        onHoverItem: @escaping @MainActor @Sendable (String, Bool) -> Void,
        onSelect: (@MainActor @Sendable (UsageEffortTier) -> Void)?
    ) {
        self.row = row
        self.hasPricedData = hasPricedData
        self.isCompactWidth = isCompactWidth
        self.isDark = isDark
        self.accent = accent
        self.isHovered = isHovered
        self.reduceMotion = reduceMotion
        self.onHoverItem = onHoverItem
        self.onSelect = onSelect
    }

    nonisolated static func == (lhs: UsageEffortTierRowView, rhs: UsageEffortTierRowView) -> Bool {
        lhs.row == rhs.row
            && lhs.hasPricedData == rhs.hasPricedData
            && lhs.isCompactWidth == rhs.isCompactWidth
            && lhs.isDark == rhs.isDark
            && lhs.isHovered == rhs.isHovered
            && lhs.reduceMotion == rhs.reduceMotion
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        let isStandard = row.tier == .standard
        let savingsColor: Color = switch row.savingsTone {
        case .positive: HimalayaColor.statusGreen(isDark)
        case .negative: HimalayaColor.statusRed(isDark)
        case .neutral, .unavailable: HimalayaColor.textTertiary(isDark)
        }
        let thinkingDisplay = row.thinkingReportedRequestCount > 0 ? row.thinkingShareText : "—"

        let content = HStack(spacing: 6) {
            Text(verbatim: row.displayTitle)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(
                    isStandard
                        ? HimalayaColor.textSecondary(isDark)
                        : HimalayaColor.textPrimary(isDark)
                )
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(minWidth: 100, maxWidth: .infinity, alignment: .leading)

            if !isCompactWidth {
                Text(verbatim: row.requestCountText)
                    .font(.system(size: 11.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
                    .lineLimit(1)
                    .frame(width: 56, alignment: .trailing)
            }

            Text(verbatim: row.costText)
                .font(.system(size: 11.5, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(HimalayaColor.textPrimary(isDark))
                .lineLimit(1)
                .frame(width: 72, alignment: .trailing)

            VStack(alignment: .trailing, spacing: 4) {
                Text(verbatim: row.sharePctText)
                    .font(.system(size: 11.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
                    .lineLimit(1)

                ZStack(alignment: .leading) {
                    Capsule(style: .circular)
                        .fill(HimalayaColor.segmentedTrack(isDark))
                        .frame(width: 48, height: 3)

                    if row.clampedShare > 0 {
                        Capsule(style: .circular)
                            .fill(isStandard ? HimalayaColor.textTertiary(isDark) : accent)
                            .frame(width: max(2, round(48 * row.clampedShare)), height: 3)
                    }
                }
            }
            .frame(width: 64, alignment: .trailing)

            if !isCompactWidth {
                Text(verbatim: thinkingDisplay)
                    .font(.system(size: 11.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
                    .lineLimit(1)
                    .frame(width: 56, alignment: .trailing)

                Text(verbatim: row.savingsText)
                    .font(.system(size: 11.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(hasPricedData ? savingsColor : HimalayaColor.textTertiary(isDark))
                    .lineLimit(1)
                    .frame(width: 72, alignment: .trailing)
            }
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 6)
        .frame(minHeight: 48)
        .background(isHovered ? HimalayaColor.hoverNeutral(isDark) : Color.clear, in: shape)
        .overlay(HimalayaFocusRing(shape: shape, isVisible: focusPhase == .keyboard))
        .contentShape(Rectangle())

        VStack(alignment: .leading, spacing: 0) {
            if row.showTopDivider {
                HimalayaRowDivider()
            }

            if let onSelect {
                Button {
                    HimalayaHaptics.snap()
                    onSelect(row.tier)
                } label: {
                    content
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .focused($isFocused)
                .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isHovered)
                .help(row.helpText)
                .accessibilityLabel("\(row.displayTitle), \(row.costText), \(row.sharePctText)")
                .onHover { hovering in
                    onHoverItem(row.id, hovering)
                }
                .onChange(of: isFocused) { _, focused in
                    focusPhase = (focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()) ? .keyboard : .idle
                }
            } else {
                content
                    .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isHovered)
                    .help(row.helpText)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("\(row.displayTitle), \(row.costText), \(row.sharePctText)")
                    .onHover { hovering in
                        onHoverItem(row.id, hovering)
                    }
            }
        }
    }
}

// MARK: - Client Surface Attribution Table (Backward-Compatible Legacy Wrapper)

internal struct UsageClientSurfacesTableSectionView: View {
    let rows: [UsageClientSurfaceRowSnapshot]
    let hasPricedData: Bool
    let l10n: L10n
    let isDark: Bool
    let onSelectClient: (@MainActor @Sendable (UsageClientSurface) -> Void)?

    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var rowLayout: UsageCompactRowLayoutMachine = .unmeasured
    @State private var interaction: UsageScatterInteractionMachine = UsageScatterInteractionMachine()
    @State private var graceTimerTask: Task<Void, Never>? = nil

    init(
        rows: [UsageClientSurfaceRowSnapshot],
        hasPricedData: Bool,
        l10n: L10n,
        isDark: Bool,
        onSelectClient: (@MainActor @Sendable (UsageClientSurface) -> Void)? = nil
    ) {
        self.rows = rows
        self.hasPricedData = hasPricedData
        self.l10n = l10n
        self.isDark = isDark
        self.onSelectClient = onSelectClient
    }

    var body: some View {
        let compact = rowLayout.isCompact
        let activeHoverID = interaction.activePointID
        let accent = theme.accent
        let reduce = reduceMotion
        let onHoverItem = makeHoverAction()
        let onSelect = onSelectClient

        VStack(alignment: .leading, spacing: 0) {
            if rows.isEmpty {
                HimalayaEmptyStateView(
                    kind: .initial,
                    title: l10n.usageEmptyClientSurfaces
                ) {
                    UsageModuleMark(size: 20, isSelected: false)
                }
            } else {
                headerRow(isCompact: compact)

                HimalayaRowDivider()

                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(rows) { @Sendable row in
                        UsageClientSurfaceRowView(
                            row: row,
                            hasPricedData: hasPricedData,
                            isCompactWidth: compact,
                            isDark: isDark,
                            accent: accent,
                            isHovered: activeHoverID == row.id,
                            reduceMotion: reduce,
                            onHoverItem: onHoverItem,
                            onSelect: onSelect
                        )
                        .equatable()
                    }
                }
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { width in
            guard width > 0 else { return }
            let nextLayout = UsageCompactRowLayoutMachine.next(from: rowLayout, width: Double(width))
            if rowLayout != nextLayout {
                rowLayout = nextLayout
            }
        }
        .onDisappear {
            graceTimerTask?.cancel()
            graceTimerTask = nil
        }
    }

    private func makeHoverAction() -> @MainActor @Sendable (String, Bool) -> Void {
        let interactionBinding = $interaction
        let graceTaskBinding = $graceTimerTask
        return { @MainActor id, hovering in
            UsageListHoverCoordinator.handleHoverChange(
                id: id,
                hovering: hovering,
                interaction: interactionBinding,
                graceTimerTask: graceTaskBinding
            )
        }
    }

    private func headerRow(isCompact: Bool) -> some View {
        HStack(spacing: 6) {
            Text(l10n.usageColClientSurface)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                .lineLimit(1)
                .frame(minWidth: 100, maxWidth: .infinity, alignment: .leading)

            if !isCompact {
                Text(l10n.usageColRequests)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    .lineLimit(1)
                    .frame(width: 56, alignment: .trailing)
            }

            Text(l10n.usageColCost)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                .lineLimit(1)
                .frame(width: 72, alignment: .trailing)

            Text(l10n.usageColShare)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                .lineLimit(1)
                .frame(width: 64, alignment: .trailing)

            if !isCompact {
                Text(l10n.usageColCacheNetSavings)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    .lineLimit(1)
                    .frame(width: 72, alignment: .trailing)
            }
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 6)
    }
}

private struct UsageClientSurfaceRowView: View, Equatable {
    let row: UsageClientSurfaceRowSnapshot
    let hasPricedData: Bool
    let isCompactWidth: Bool
    let isDark: Bool
    let accent: Color
    let isHovered: Bool
    let reduceMotion: Bool
    let onHoverItem: @MainActor @Sendable (String, Bool) -> Void
    let onSelect: (@MainActor @Sendable (UsageClientSurface) -> Void)?

    @State private var focusPhase: UsageRowFocusPhase = .idle
    @FocusState private var isFocused: Bool

    nonisolated init(
        row: UsageClientSurfaceRowSnapshot,
        hasPricedData: Bool,
        isCompactWidth: Bool,
        isDark: Bool,
        accent: Color,
        isHovered: Bool,
        reduceMotion: Bool,
        onHoverItem: @escaping @MainActor @Sendable (String, Bool) -> Void,
        onSelect: (@MainActor @Sendable (UsageClientSurface) -> Void)?
    ) {
        self.row = row
        self.hasPricedData = hasPricedData
        self.isCompactWidth = isCompactWidth
        self.isDark = isDark
        self.accent = accent
        self.isHovered = isHovered
        self.reduceMotion = reduceMotion
        self.onHoverItem = onHoverItem
        self.onSelect = onSelect
    }

    nonisolated static func == (lhs: UsageClientSurfaceRowView, rhs: UsageClientSurfaceRowView) -> Bool {
        lhs.row == rhs.row
            && lhs.hasPricedData == rhs.hasPricedData
            && lhs.isCompactWidth == rhs.isCompactWidth
            && lhs.isDark == rhs.isDark
            && lhs.isHovered == rhs.isHovered
            && lhs.reduceMotion == rhs.reduceMotion
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        let savingsColor: Color = switch row.savingsTone {
        case .positive: HimalayaColor.statusGreen(isDark)
        case .negative: HimalayaColor.statusRed(isDark)
        case .neutral, .unavailable: HimalayaColor.textTertiary(isDark)
        }

        let content = HStack(spacing: 6) {
            Text(verbatim: row.displayTitle)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(
                    row.isUnknown
                        ? HimalayaColor.textTertiary(isDark)
                        : HimalayaColor.textPrimary(isDark)
                )
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(minWidth: 100, maxWidth: .infinity, alignment: .leading)

            if !isCompactWidth {
                Text(verbatim: row.requestCountText)
                    .font(.system(size: 11.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
                    .lineLimit(1)
                    .frame(width: 56, alignment: .trailing)
            }

            Text(verbatim: row.costText)
                .font(.system(size: 11.5, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(
                    row.isUnknown
                        ? HimalayaColor.textTertiary(isDark)
                        : HimalayaColor.textPrimary(isDark)
                )
                .lineLimit(1)
                .frame(width: 72, alignment: .trailing)

            VStack(alignment: .trailing, spacing: 4) {
                Text(verbatim: row.sharePctText)
                    .font(.system(size: 11.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
                    .lineLimit(1)

                ZStack(alignment: .leading) {
                    Capsule(style: .circular)
                        .fill(HimalayaColor.segmentedTrack(isDark))
                        .frame(width: 48, height: 3)

                    if row.clampedShare > 0 {
                        Capsule(style: .circular)
                            .fill(row.isUnknown ? HimalayaColor.textTertiary(isDark) : accent)
                            .frame(width: max(2, round(48 * row.clampedShare)), height: 3)
                    }
                }
            }
            .frame(width: 64, alignment: .trailing)

            if !isCompactWidth {
                Text(verbatim: row.savingsText)
                    .font(.system(size: 11.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(hasPricedData ? savingsColor : HimalayaColor.textTertiary(isDark))
                    .lineLimit(1)
                    .frame(width: 72, alignment: .trailing)
            }
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 6)
        .frame(minHeight: 48)
        .background(isHovered ? HimalayaColor.hoverNeutral(isDark) : Color.clear, in: shape)
        .overlay(HimalayaFocusRing(shape: shape, isVisible: focusPhase == .keyboard))
        .contentShape(Rectangle())

        VStack(alignment: .leading, spacing: 0) {
            if row.showTopDivider {
                HimalayaRowDivider()
            }

            if let onSelect {
                Button {
                    HimalayaHaptics.snap()
                    onSelect(row.surface)
                } label: {
                    content
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .focused($isFocused)
                .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isHovered)
                .help(row.helpText)
                .accessibilityLabel("\(row.displayTitle), \(row.costText), \(row.sharePctText)")
                .onHover { hovering in
                    onHoverItem(row.id, hovering)
                }
                .onChange(of: isFocused) { _, focused in
                    focusPhase = (focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()) ? .keyboard : .idle
                }
            } else {
                content
                    .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isHovered)
                    .help(row.helpText)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("\(row.displayTitle), \(row.costText), \(row.sharePctText)")
                    .onHover { hovering in
                        onHoverItem(row.id, hovering)
                    }
            }
        }
    }
}

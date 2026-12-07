import Foundation
import HimalayaCore
import HimalayaDesign
import SwiftUI

// MARK: - Atelier 4-Lens Attribution Panel Content (Projects | Models | Effort | Clients)

/// Refined single-line + light-subtitle 4-lens attribution list rendered inside the right card
/// of `UsageExploreAttributionGridView`.
/// Hover highlight is isolated in local `@State` (`UsageCoyoteHoverController`, 120ms Coyote time)
/// with zero bare hover booleans and zero writes to `@Observable UsageViewModel`.
internal struct UsageAttributionPanelContentView: View {
    @Bindable var viewModel: UsageViewModel
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var hoverController = UsageCoyoteHoverController()

    private static let topDriverHoverID = "__usage_attribution_top_driver__"

    var body: some View {
        let isDark = colorScheme == .dark
        let accent = theme.accent
        let reduce = reduceMotion
        let lens = viewModel.attributionLens
        let hasMetadata = viewModel.hasConversationMetadata
        let topDriver = hasMetadata ? viewModel.attributionTopDriverSnapshot(l10n: l10n) : nil
        let rows = buildCompactRows(for: lens, hasMetadata: hasMetadata)
        let activeHoverID = hoverController.activePointID
        let controller = hoverController
        let onHoverItem: @MainActor @Sendable (String, Bool) -> Void = { id, hovering in
            if hovering {
                controller.send(.pointerHovered(nearestID: id))
            } else if controller.hoveredPointID == id {
                controller.send(.pointerExited)
            }
        }
        let vm = viewModel
        let onSelectAction: @MainActor @Sendable (UsageAttributionRowAction) -> Void = { action in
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
                    onHoverChanged: { onHoverItem(topDriverID, $0) },
                    onOpen: {
                        HimalayaHaptics.snap()
                        vm.pushSessionDetail(driver.rootConversationID)
                    }
                )
            }

            if rows.isEmpty {
                HimalayaEmptyStateView(kind: .initial, title: emptyStateTitle(for: lens)) {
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
        .onChange(of: lens) { _, _ in hoverController.reset() }
        .onChange(of: viewModel.rowDataRevision) { _, _ in
            var validIDs = Set(rows.map(\.id))
            if topDriver != nil { validIDs.insert(Self.topDriverHoverID) }
            hoverController.send(.reconcilePoints(validIDs: validIDs))
        }
        .onDisappear { hoverController.reset() }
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
            let byID = Dictionary(viewModel.snapshot.workspaces.map { ($0.workspaceID, $0) }, uniquingKeysWith: { _, last in last })
            return viewModel.workspaceRowSnapshots(l10n: l10n).map { row in
                let raw = byID[row.workspaceID]
                let unpricedCount = raw?.unpricedRequestCount ?? 0
                let isCompletelyUnpriced = !hasPricedData || (raw != nil && raw?.pricedRequestCount == 0 && unpricedCount > 0)
                return UsageAttributionCompactRowItem(
                    id: "ws:\(row.workspaceID)",
                    title: (!hasMetadata && row.isUnassigned) ? l10n.usageWorkspaceOfflineUnassigned : row.displayTitle,
                    subtitle: l10n.usageAttributionWorkspaceSubtitle(
                        sessions: raw?.sessionCount ?? 0,
                        requests: row.requestCountText,
                        longContextCount: row.longContextRequestCount,
                        unpricedCount: unpricedCount,
                        hasMetadata: hasMetadata
                    ),
                    costText: isCompletelyUnpriced ? "—" : row.costText,
                    isCostAmber: isCompletelyUnpriced,
                    isMutedTitle: row.isUnassigned || !hasMetadata,
                    sharePctText: isCompletelyUnpriced ? "—" : row.sharePctText,
                    clampedShare: isCompletelyUnpriced ? 0.0 : row.clampedShare,
                    helpText: hasMetadata ? l10n.usageWorkspaceDrillDownHelp : l10n.usageSessionsMetadataOfflineInspectRequests,
                    action: hasMetadata ? .workspaceSessions(row.workspaceID) : .offlineWorkspaceRequests,
                    showTopDivider: row.showTopDivider
                )
            }

        case .models:
            let byID = Dictionary(viewModel.sortedModels.map { ($0.canonicalFamilyID, $0) }, uniquingKeysWith: { _, last in last })
            let totalWindowCost = UsageViewModel.decimalToDouble(viewModel.snapshot.totalCostUSD)
            let totalWindowTokens = Double(max(Int64(1), viewModel.heroMetrics.totalTokens))
            return viewModel.rowSnapshots(l10n: l10n).map { row in
                let raw = byID[row.id]
                let reqText = raw.map { UsageViewModel.formatExactInteger(Int64($0.requestCount)) } ?? row.requestsSubtitle
                let share: Double = {
                    guard let raw, !row.isUnpriced else { return 0.0 }
                    if hasPricedData, let cost = raw.totalCostUSD, totalWindowCost > 0 {
                        return min(max(UsageViewModel.decimalToDouble(cost) / totalWindowCost, 0.0), 1.0)
                    }
                    return min(max(Double(raw.totalTokens) / totalWindowTokens, 0.0), 1.0)
                }()
                return UsageAttributionCompactRowItem(
                    id: "model:\(row.id)",
                    title: row.displayName,
                    subtitle: l10n.usageAttributionModelSubtitle(
                        requests: reqText,
                        speedText: row.estimatedSpeedText,
                        hitPctText: row.cacheHitText,
                        isUnpriced: row.isUnpriced
                    ),
                    costText: row.isUnpriced ? "—" : row.costText,
                    isCostAmber: row.isUnpriced,
                    isMutedTitle: row.isUnpriced,
                    sharePctText: row.isUnpriced ? "—" : UsageViewModel.formatWholePercent(share),
                    clampedShare: share,
                    helpText: l10n.usageAttributionDrillRequestsHelp,
                    action: .attributionFilter(.modelFamily(row.id)),
                    showTopDivider: row.showTopDivider
                )
            }

        case .effortTiers:
            return viewModel.effortRowSnapshots(l10n: l10n).map { row in
                let thinkingPct: String? = row.thinkingReportedRequestCount > 0 ? row.thinkingShareText : nil
                return UsageAttributionCompactRowItem(
                    id: "effort:\(row.tier.rawValue)",
                    title: row.tier == .standard ? l10n.usageEffortStandardUnspecified : row.displayTitle,
                    subtitle: l10n.usageAttributionEffortSubtitle(requests: row.requestCountText, thinkingPctText: thinkingPct),
                    costText: row.costText,
                    isCostAmber: row.costText == "—",
                    isMutedTitle: row.tier == .standard,
                    sharePctText: row.sharePctText,
                    clampedShare: row.clampedShare,
                    helpText: l10n.usageAttributionDrillRequestsHelp,
                    action: .attributionFilter(.effortTier(row.tier)),
                    showTopDivider: row.showTopDivider
                )
            }

        case .clientSurfaces:
            let sessionsBySurface = Dictionary(
                viewModel.snapshot.clientSurfaces.map { ($0.surface, $0.sessionCount) },
                uniquingKeysWith: { _, last in last }
            )
            return viewModel.clientSurfaceRowSnapshots(l10n: l10n).map { row in
                UsageAttributionCompactRowItem(
                    id: "client:\(row.surface.rawValue)",
                    title: row.displayTitle,
                    subtitle: l10n.usageAttributionClientSubtitle(
                        requests: row.requestCountText,
                        sessions: sessionsBySurface[row.surface] ?? 0,
                        subagents: row.subagentCount,
                        hasMetadata: hasMetadata
                    ),
                    costText: row.costText,
                    isCostAmber: row.costText == "—",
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

    @State private var focusPhase: UsageFocusPhase = .idle
    @FocusState private var isFocused: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: HimalayaRadius.cardInner, style: .continuous)

        Button(action: onOpen) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: driver.title)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(HimalayaColor.textPrimary(isDark))
                        .lineLimit(1).truncationMode(.tail)

                    if let subagentNote = driver.subagentShareNote {
                        Text(verbatim: "\(l10n.usageAttributionTopDriverPrefix) · \(subagentNote)")
                            .font(.system(size: 10.5)).monospacedDigit()
                            .foregroundStyle(HimalayaColor.textTertiary(isDark))
                            .lineLimit(1).truncationMode(.tail)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                HStack(spacing: 4) {
                    Text(verbatim: driver.costText)
                        .font(.system(size: 12, weight: .semibold)).monospacedDigit()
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
            .background(isHovered ? HimalayaColor.hoverNeutral(isDark) : HimalayaColor.inputSurface(isDark), in: shape)
            .overlay(
                ZStack {
                    shape.strokeBorder(HimalayaColor.borderSubtle(isDark).opacity(0.65), lineWidth: 1)
                    HimalayaFocusRing(shape: shape, isVisible: focusPhase.isKeyboard)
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
        .onHover { onHoverChanged($0) }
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

    @State private var focusPhase: UsageFocusPhase = .idle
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
        self.item = item; self.isHovered = isHovered; self.isDark = isDark
        self.accent = accent; self.reduceMotion = reduceMotion
        self.onHoverItem = onHoverItem; self.onSelect = onSelect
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
            if item.showTopDivider { HimalayaRowDivider() }

            Button { onSelect(item.action) } label: {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text(verbatim: item.title)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(item.isMutedTitle ? HimalayaColor.textSecondary(isDark) : HimalayaColor.textPrimary(isDark))
                            .lineLimit(1).truncationMode(.tail)
                            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

                        Text(verbatim: item.costText)
                            .font(.system(size: 12.5, weight: .semibold)).monospacedDigit()
                            .foregroundStyle(item.isCostAmber ? HimalayaColor.statusAmber(isDark) : HimalayaColor.textPrimary(isDark))
                            .lineLimit(1).fixedSize(horizontal: true, vertical: false)
                    }

                    HStack(alignment: .center, spacing: 10) {
                        Text(verbatim: item.subtitle)
                            .font(.system(size: 11)).monospacedDigit()
                            .foregroundStyle(HimalayaColor.textSecondary(isDark))
                            .lineLimit(1).truncationMode(.tail)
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
                                .font(.system(size: 11)).monospacedDigit()
                                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                                .lineLimit(1).frame(width: 34, alignment: .trailing)
                        }
                        .fixedSize(horizontal: true, vertical: false)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 9)
                .frame(minHeight: 50)
                .background(isHovered ? HimalayaColor.hoverNeutral(isDark) : Color.clear, in: shape)
                .overlay(HimalayaFocusRing(shape: shape, isVisible: focusPhase.isKeyboard))
                .contentShape(Rectangle())
            }
            .buttonStyle(HimalayaPressButtonStyle())
            .focusEffectDisabled()
            .focused($isFocused)
            .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isHovered)
            .help(item.helpText)
            .accessibilityLabel("\(item.title), \(item.costText), \(item.subtitle)")
            .onHover { onHoverItem(item.id, $0) }
            .onChange(of: isFocused) { _, focused in
                focusPhase = (focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()) ? .keyboard : .idle
            }
        }
    }
}

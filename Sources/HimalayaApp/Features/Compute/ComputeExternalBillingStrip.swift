import HimalayaCore
import HimalayaDesign
import SwiftUI

/// Orthogonal borderless external-billing strip above the stage card (0pt when hidden).
struct ComputeExternalBillingStrip: View {
    @Bindable var viewModel: ComputeViewModel
    let l10n: L10n; let isCompact: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let isDark = colorScheme == .dark
        let phase = viewModel.orphanBannerMachine.bannerPhase
        let sessions = viewModel.externalSessionsOrdered
        let anyAttaching = viewModel.orphanBannerMachine.isAnyRowAttaching
        let rowModels = buildRowModels(sessions: sessions)
        let currentL10n = l10n
        let onTakeover: @MainActor @Sendable (String) -> Void = { [viewModel] ep in viewModel.takeoverExternalSessionAsNewSlot(endpoint: ep) }
        let onStop: @MainActor @Sendable (String) -> Void = { [viewModel] ep in viewModel.handleExternalStopButton(endpoint: ep) }

        if phase != .hidden {
            VStack(alignment: .leading, spacing: 0) {
                headerRow(phase: phase, sessions: sessions, isDark: isDark)
                if phase == .expanded && !rowModels.isEmpty {
                    VStack(alignment: .leading, spacing: 0) {
                        HimalayaRowDivider()
                        ForEach(rowModels) { @Sendable model in
                            ComputeExternalInstanceRow(
                                session: model.session, rowPhase: model.rowPhase, isAnyAttaching: anyAttaching,
                                isCompact: isCompact, originLabel: model.originLabel,
                                accountLabel: model.accountLabel, l10n: currentL10n, isDark: isDark,
                                onTakeover: { onTakeover(model.session.endpoint) }, onStopTap: { onStop(model.session.endpoint) }
                            )
                        }
                        if sessions.count >= 2 {
                            HStack {
                                Spacer()
                                let confirming = viewModel.orphanBannerMachine.bulkStop.isConfirming
                                HimalayaDestructiveButton(confirming ? l10n.computeExternalConfirmStopAll : l10n.computeExternalStopAll, prominence: confirming ? .solid : .subtle, isDisabled: anyAttaching) {
                                    viewModel.handleExternalStopAllButton()
                                }
                            }
                            .padding(.top, 8).padding(.bottom, 2)
                        }
                    }
                    .padding(.leading, 26).transition(.opacity)
                }
            }
            .animation(HimalayaMotion.standard(reduceMotion: reduceMotion), value: phase)
        }
    }

    private func buildRowModels(sessions: [ColabServerSession]) -> [ComputeExternalRowModel] {
        let multiAccount = viewModel.accounts.count >= 2
        var rowModels: [ComputeExternalRowModel] = []
        for s in sessions {
            let accountLabel: String? = if multiAccount, let badge = viewModel.accountBadge(for: s.accountID) {
                l10n.computeAccountBadgeShort(badge)
            } else {
                nil
            }
            rowModels.append(ComputeExternalRowModel(
                session: s,
                rowPhase: viewModel.orphanBannerMachine.rowPhase(for: s.endpoint) ?? .idle,
                originLabel: originText(for: s.origin),
                accountLabel: accountLabel
            ))
        }
        return rowModels
    }

    @ViewBuilder
    private func headerRow(phase: OrphanBannerPhase, sessions: [ColabServerSession], isDark: Bool) -> some View {
        HStack(spacing: 10) {
            switch phase {
            case .hidden: EmptyView()
            case .settled:
                HimalayaIcon("checkmark.circle.fill", size: 14).foregroundStyle(HimalayaColor.statusGreen(isDark)).accessibilityHidden(true)
                Text(l10n.computeExternalSettled).font(.system(size: 13, weight: .medium)).foregroundStyle(HimalayaColor.statusGreen(isDark))
                Spacer()
            case .scanFailed:
                HimalayaIcon("exclamationmark.triangle.fill", size: 14).foregroundStyle(HimalayaColor.statusAmber(isDark)).accessibilityHidden(true)
                Text(l10n.computeExternalScanFailed).font(.system(size: 13)).foregroundStyle(HimalayaColor.textPrimary(isDark))
                    .lineLimit(isCompact ? 2 : 1).truncationMode(.tail)
                Spacer()
                HimalayaSecondaryButton(l10n.retryAction) { viewModel.retryExternalSessionScan() }
            case .collapsed, .expanded:
                HimalayaIcon("exclamationmark.triangle.fill", size: 14).foregroundStyle(HimalayaColor.statusAmber(isDark)).accessibilityHidden(true)
                Text(l10n.computeExternalSummary(count: sessions.count, rateCU: viewModel.externalTotalCUPerHour, compact: isCompact))
                    .font(.system(size: 13)).monospacedDigit().foregroundStyle(HimalayaColor.textPrimary(isDark)).lineLimit(1).truncationMode(.tail)
                Spacer()
                HimalayaSecondaryButton(phase == .expanded ? l10n.computeExternalCollapse : l10n.computeExternalInspect) { viewModel.toggleExternalBannerExpanded() }
            }
        }
        .padding(.horizontal, 4).frame(minHeight: 44)
    }

    private func originText(for origin: ColabSessionOrigin) -> String {
        switch origin {
        case .managedByHimalaya: return "Himalaya"
        case .externalBrowser: return l10n.computeExternalOriginBrowser
        case .externalTerminal: return l10n.computeExternalOriginTerminal
        case .unnamedExternal: return l10n.computeExternalOriginUnnamed
        }
    }
}

private struct ComputeExternalRowModel: Identifiable, Sendable {
    let session: ColabServerSession; let rowPhase: OrphanRowPhase; let originLabel: String; let accountLabel: String?
    var id: String { session.endpoint }
}

private struct ComputeExternalInstanceRow: View {
    let session: ColabServerSession; let rowPhase: OrphanRowPhase; let isAnyAttaching: Bool
    let isCompact: Bool; let originLabel: String; let accountLabel: String?; let l10n: L10n; let isDark: Bool
    let onTakeover: @MainActor @Sendable () -> Void; let onStopTap: @MainActor @Sendable () -> Void

    nonisolated init(
        session: ColabServerSession, rowPhase: OrphanRowPhase, isAnyAttaching: Bool,
        isCompact: Bool, originLabel: String, accountLabel: String?, l10n: L10n, isDark: Bool,
        onTakeover: @escaping @MainActor @Sendable () -> Void, onStopTap: @escaping @MainActor @Sendable () -> Void
    ) {
        self.session = session; self.rowPhase = rowPhase; self.isAnyAttaching = isAnyAttaching
        self.isCompact = isCompact; self.originLabel = originLabel; self.accountLabel = accountLabel
        self.l10n = l10n; self.isDark = isDark; self.onTakeover = onTakeover; self.onStopTap = onStopTap
    }

    var body: some View {
        let acctSegment = accountLabel.map { " · \($0)" } ?? ""
        let titleText = "\(session.hardwareLabel) · \(originLabel)\(acctSegment) · \(String(format: "%.1f", session.estimatedCUPerHour)) \(l10n.computeCUPerHourUnit)"
        VStack(spacing: 0) {
            ComputeAdaptiveStack(isCompact: isCompact, compactSpacing: 8, regularSpacing: 10) {
                Text(titleText).font(.system(size: 13)).monospacedDigit().foregroundStyle(HimalayaColor.textPrimary(isDark))
                    .lineLimit(isCompact ? 2 : 1).truncationMode(.tail).help(session.endpoint)
            } trailing: { rowControls }
            .padding(.vertical, isCompact ? 8 : 6).frame(minHeight: 48, alignment: isCompact ? .leading : .center)
            HimalayaRowDivider()
        }
    }

    @ViewBuilder
    private var rowControls: some View {
        switch rowPhase {
        case .verifyingStop, .attaching:
            HStack(spacing: 6) {
                LeadingIndicatorSlot(idleContent: .none, isLoading: true, isConfirmed: false, checkmarkColor: HimalayaColor.statusGreen(isDark))
                Text(rowPhase == .verifyingStop ? l10n.computeExternalVerifyingStop : l10n.computeStageReattaching)
                    .font(.system(size: 12.5)).foregroundStyle(HimalayaColor.textSecondary(isDark))
            }
        case .stopped:
            HStack(spacing: 6) {
                HimalayaIcon("checkmark", size: 11).foregroundStyle(HimalayaColor.statusGreen(isDark)).accessibilityHidden(true)
                Text(l10n.computeExternalStoppedBilling).font(.system(size: 12.5, weight: .medium)).foregroundStyle(HimalayaColor.statusGreen(isDark))
            }
        case .unverifiedStop:
            HStack(spacing: 8) {
                Text(l10n.computeExternalStopUnverified).font(.system(size: 12)).foregroundStyle(HimalayaColor.statusAmber(isDark))
                HimalayaSecondaryButton(l10n.retryAction, isDisabled: isAnyAttaching, action: onStopTap)
            }
        case .idle, .confirmingStop:
            let confirming = rowPhase.isConfirmingStop
            HStack(spacing: 8) {
                HimalayaSecondaryButton(l10n.computeExternalTakeoverAsNewSlot, isDisabled: isAnyAttaching, action: onTakeover)
                    .help(l10n.computeExternalTakeoverAsNewSlotHelp)
                HimalayaDestructiveButton(confirming ? l10n.computeExternalConfirmStop : l10n.computeExternalStop, prominence: confirming ? .solid : .subtle, isDisabled: isAnyAttaching, action: onStopTap)
            }
        }
    }
}

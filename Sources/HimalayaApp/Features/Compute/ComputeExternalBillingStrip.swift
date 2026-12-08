import HimalayaCore
import HimalayaDesign
import SwiftUI

/// Orthogonal borderless external-billing strip above the stage card.
/// - Occupies `0pt` when `bannerPhase == .hidden`.
/// - Supports inline expansion, Takeover (disabled when pipeline busy), 2-step 3s Stop, Stop All,
///   strict mutex locking when any row is attaching, 1.2s settled confirmation, and fail-closed `scanFailed`.
struct ComputeExternalBillingStrip: View {
    @Bindable var viewModel: ComputeViewModel
    let l10n: L10n
    let isCompact: Bool

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let isDark = colorScheme == .dark
        let phase = viewModel.orphanBannerMachine.bannerPhase
        let sessions = viewModel.externalSessionsOrdered
        let anyAttaching = viewModel.orphanBannerMachine.isAnyRowAttaching
        let pipelineBusy = viewModel.pipelineMachine.isBusy
        let rowModels: [ComputeExternalRowModel] = sessions.map { session in
            ComputeExternalRowModel(
                session: session,
                rowPhase: viewModel.orphanBannerMachine.rowPhase(for: session.endpoint) ?? .idle,
                originLabel: originText(for: session.origin)
            )
        }
        let currentL10n = l10n
        let onTakeoverAction: @MainActor @Sendable (String) -> Void = { [viewModel] endpoint in
            viewModel.requestTakeoverExternalSession(endpoint: endpoint)
        }
        let onStopAction: @MainActor @Sendable (String) -> Void = { [viewModel] endpoint in
            viewModel.handleExternalStopButton(endpoint: endpoint)
        }

        if phase != .hidden {
            VStack(alignment: .leading, spacing: 0) {
                headerRow(phase: phase, sessions: sessions, isDark: isDark)

                if phase == .expanded && !rowModels.isEmpty {
                    VStack(alignment: .leading, spacing: 0) {
                        HimalayaRowDivider()
                        ForEach(rowModels) { @Sendable model in
                            ComputeExternalInstanceRow(
                                session: model.session,
                                rowPhase: model.rowPhase,
                                isAnyAttaching: anyAttaching,
                                isPipelineBusy: pipelineBusy,
                                isCompact: isCompact,
                                originLabel: model.originLabel,
                                l10n: currentL10n,
                                isDark: isDark,
                                onTakeover: { onTakeoverAction(model.session.endpoint) },
                                onStopTap: { onStopAction(model.session.endpoint) }
                            )
                        }

                        if sessions.count >= 2 {
                            HStack {
                                Spacer()
                                let isConfirmingAll = viewModel.orphanBannerMachine.bulkStop.isConfirming
                                HimalayaDestructiveButton(
                                    isConfirmingAll ? l10n.computeExternalConfirmStopAll : l10n.computeExternalStopAll,
                                    prominence: isConfirmingAll ? .solid : .subtle,
                                    isDisabled: anyAttaching
                                ) {
                                    viewModel.handleExternalStopAllButton()
                                }
                            }
                            .padding(.top, 8)
                            .padding(.bottom, 2)
                        }
                    }
                    .padding(.leading, 26)
                    .transition(.opacity)
                }
            }
            .animation(HimalayaMotion.standard(reduceMotion: reduceMotion), value: phase)
        }
    }

    @ViewBuilder
    private func headerRow(
        phase: OrphanBannerPhase,
        sessions: [ColabServerSession],
        isDark: Bool
    ) -> some View {
        HStack(spacing: 10) {
            switch phase {
            case .hidden:
                EmptyView()

            case .settled:
                HimalayaIcon("checkmark.circle.fill", size: 14)
                    .foregroundStyle(HimalayaColor.statusGreen(isDark))
                    .accessibilityHidden(true)
                Text(l10n.computeExternalSettled)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(HimalayaColor.statusGreen(isDark))
                Spacer()

            case .scanFailed:
                HimalayaIcon("exclamationmark.triangle.fill", size: 14)
                    .foregroundStyle(HimalayaColor.statusAmber(isDark))
                    .accessibilityHidden(true)
                Text(l10n.computeExternalScanFailed)
                    .font(.system(size: 13))
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                    .lineLimit(isCompact ? 2 : 1)
                    .truncationMode(.tail)
                Spacer()
                HimalayaSecondaryButton(l10n.retryAction) {
                    viewModel.retryExternalSessionScan()
                }

            case .collapsed, .expanded:
                HimalayaIcon("exclamationmark.triangle.fill", size: 14)
                    .foregroundStyle(HimalayaColor.statusAmber(isDark))
                    .accessibilityHidden(true)
                Text(
                    l10n.computeExternalSummary(
                        count: sessions.count,
                        rateCU: viewModel.externalTotalCUPerHour,
                        compact: isCompact
                    )
                )
                .font(.system(size: 13))
                .monospacedDigit()
                .foregroundStyle(HimalayaColor.textPrimary(isDark))
                .lineLimit(1)
                .truncationMode(.tail)
                Spacer()
                HimalayaSecondaryButton(
                    phase == .expanded ? l10n.computeExternalCollapse : l10n.computeExternalInspect
                ) {
                    viewModel.toggleExternalBannerExpanded()
                }
            }
        }
        .padding(.horizontal, 4)
        .frame(minHeight: 44)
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
    let session: ColabServerSession
    let rowPhase: OrphanRowPhase
    let originLabel: String
    var id: String { session.endpoint }
}

private struct ComputeExternalInstanceRow: View {
    let session: ColabServerSession
    let rowPhase: OrphanRowPhase
    let isAnyAttaching: Bool
    let isPipelineBusy: Bool
    let isCompact: Bool
    let originLabel: String
    let l10n: L10n
    let isDark: Bool
    let onTakeover: @MainActor @Sendable () -> Void
    let onStopTap: @MainActor @Sendable () -> Void

    nonisolated init(
        session: ColabServerSession,
        rowPhase: OrphanRowPhase,
        isAnyAttaching: Bool,
        isPipelineBusy: Bool,
        isCompact: Bool,
        originLabel: String,
        l10n: L10n,
        isDark: Bool,
        onTakeover: @escaping @MainActor @Sendable () -> Void,
        onStopTap: @escaping @MainActor @Sendable () -> Void
    ) {
        self.session = session
        self.rowPhase = rowPhase
        self.isAnyAttaching = isAnyAttaching
        self.isPipelineBusy = isPipelineBusy
        self.isCompact = isCompact
        self.originLabel = originLabel
        self.l10n = l10n
        self.isDark = isDark
        self.onTakeover = onTakeover
        self.onStopTap = onStopTap
    }

    var body: some View {
        let rateStr = String(format: "%.1f", session.estimatedCUPerHour)
        let titleText = "\(session.hardwareLabel) · \(originLabel) · \(rateStr) \(l10n.computeCUPerHourUnit)"

        VStack(spacing: 0) {
            if isCompact {
                VStack(alignment: .leading, spacing: 8) {
                    Text(titleText)
                        .font(.system(size: 13))
                        .monospacedDigit()
                        .foregroundStyle(HimalayaColor.textPrimary(isDark))
                        .lineLimit(2)
                        .truncationMode(.tail)
                        .help(session.endpoint)

                    rowControls
                }
                .padding(.vertical, 8)
                .frame(minHeight: 48, alignment: .leading)
            } else {
                HStack(spacing: 10) {
                    Text(titleText)
                        .font(.system(size: 13))
                        .monospacedDigit()
                        .foregroundStyle(HimalayaColor.textPrimary(isDark))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(session.endpoint)

                    Spacer(minLength: 8)

                    rowControls
                }
                .padding(.vertical, 6)
                .frame(minHeight: 48)
            }

            HimalayaRowDivider()
        }
    }

    @ViewBuilder
    private var rowControls: some View {
        switch rowPhase {
        case .verifyingStop:
            HStack(spacing: 6) {
                LeadingIndicatorSlot(
                    idleContent: .none,
                    isLoading: true,
                    isConfirmed: false,
                    checkmarkColor: HimalayaColor.statusGreen(isDark)
                )
                Text(l10n.computeExternalVerifyingStop)
                    .font(.system(size: 12.5))
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
            }

        case .stopped:
            HStack(spacing: 6) {
                HimalayaIcon("checkmark", size: 11)
                    .foregroundStyle(HimalayaColor.statusGreen(isDark))
                    .accessibilityHidden(true)
                Text(l10n.computeExternalStoppedBilling)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(HimalayaColor.statusGreen(isDark))
            }

        case .attaching:
            HStack(spacing: 6) {
                LeadingIndicatorSlot(
                    idleContent: .none,
                    isLoading: true,
                    isConfirmed: false,
                    checkmarkColor: HimalayaColor.statusGreen(isDark)
                )
                Text(l10n.computeStageReattaching)
                    .font(.system(size: 12.5))
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
            }

        case .unverifiedStop:
            HStack(spacing: 8) {
                Text(l10n.computeExternalStopUnverified)
                    .font(.system(size: 12))
                    .foregroundStyle(HimalayaColor.statusAmber(isDark))
                HimalayaSecondaryButton(l10n.retryAction, isDisabled: isAnyAttaching) {
                    onStopTap()
                }
            }

        case .idle, .confirmingStop:
            let isConfirming = rowPhase.isConfirmingStop
            HStack(spacing: 8) {
                HimalayaSecondaryButton(
                    l10n.computeExternalTakeover,
                    isDisabled: isPipelineBusy || isAnyAttaching
                ) {
                    onTakeover()
                }
                .help(l10n.computeExternalTakeoverHelp)

                HimalayaDestructiveButton(
                    isConfirming ? l10n.computeExternalConfirmStop : l10n.computeExternalStop,
                    prominence: isConfirming ? .solid : .subtle,
                    isDisabled: isAnyAttaching
                ) {
                    onStopTap()
                }
            }
        }
    }
}

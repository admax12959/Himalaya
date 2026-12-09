import HimalayaCore
import HimalayaDesign
import SwiftUI

/// Up to 3 recent-run rows inside a `ConcentricCard` below the stage card (shown only in idle standby when non-empty).
struct ComputeRecentRunsView: View {
    @Bindable var viewModel: ComputeViewModel
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme

    var body: some View {
        let isDark = colorScheme == .dark
        let accent = theme.accent
        let isBusy = viewModel.pipelineMachine.isBusy || viewModel.sniperMachine.state.isActive
        let loadLabel = l10n.computeRecentLoad
        let takeoverBadge = l10n.computeRecentTakeoverBadge
        let visibleRows = buildVisibleRows()
        let onLoadEntry: @MainActor @Sendable (ComputeRunHistoryEntry) -> Void = { [viewModel] entry in
            viewModel.loadRecentRun(entry)
        }

        if !visibleRows.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                HimalayaSectionHeader(l10n.computeRecentRunsTitle)
                ConcentricCard {
                    ForEach(visibleRows) { @Sendable row in
                        ComputeRecentRunRowView(
                            entry: row.entry, subtitle: row.subtitle, outcomeTone: row.outcomeTone,
                            showLeadingDivider: row.showLeadingDivider, loadLabel: loadLabel,
                            takeoverBadge: takeoverBadge, isPipelineBusy: isBusy, isDark: isDark, accent: accent
                        ) { onLoadEntry(row.entry) }
                    }
                }
            }
        }
    }

    private func buildVisibleRows() -> [ComputeRecentRunRowModel] {
        var rows: [ComputeRecentRunRowModel] = []
        for (index, entry) in viewModel.recentRuns.prefix(3).enumerated() {
            let subtitle = "\(ComputeViewModel.formatClockHHMM(entry.startedAt)) · \(ComputeViewModel.formatDuration(entry.durationSeconds)) · \(String(format: "%.2f CU", entry.estimatedCostCU)) · \(l10n.computeOutcomeLabel(entry.outcome))"
            let tone: ComputeRecentOutcomeTone = switch entry.outcome {
            case .stoppedAndSaved, .stoppedWithoutSaving, .idleAutoStoppedAndSaved, .idleAutoStoppedWithoutSaving: .success
            case .sessionLost: .failed
            case .balanceFloorStopped, .maxRunLimitStopped, .cancelled: .neutral
            }
            rows.append(ComputeRecentRunRowModel(entry: entry, subtitle: subtitle, outcomeTone: tone, showLeadingDivider: index > 0))
        }
        return rows
    }
}

private enum ComputeRecentOutcomeTone: Sendable, Equatable { case success, failed, neutral }

private struct ComputeRecentRunRowModel: Identifiable, Sendable {
    let entry: ComputeRunHistoryEntry
    let subtitle: String
    let outcomeTone: ComputeRecentOutcomeTone
    let showLeadingDivider: Bool
    var id: UUID { entry.id }
}

private struct ComputeRecentRunRowView: View {
    let entry: ComputeRunHistoryEntry
    let subtitle: String
    let outcomeTone: ComputeRecentOutcomeTone
    let showLeadingDivider: Bool
    let loadLabel: String
    let takeoverBadge: String
    let isPipelineBusy: Bool
    let isDark: Bool
    let accent: Color
    let onLoad: @MainActor @Sendable () -> Void

    @State private var isLoadHovered = false

    nonisolated init(
        entry: ComputeRunHistoryEntry, subtitle: String, outcomeTone: ComputeRecentOutcomeTone,
        showLeadingDivider: Bool, loadLabel: String, takeoverBadge: String,
        isPipelineBusy: Bool, isDark: Bool, accent: Color, onLoad: @escaping @MainActor @Sendable () -> Void
    ) {
        self.entry = entry; self.subtitle = subtitle; self.outcomeTone = outcomeTone
        self.showLeadingDivider = showLeadingDivider; self.loadLabel = loadLabel
        self.takeoverBadge = takeoverBadge; self.isPipelineBusy = isPipelineBusy
        self.isDark = isDark; self.accent = accent; self.onLoad = onLoad
    }

    var body: some View {
        let dotColor: Color = switch outcomeTone {
        case .success: HimalayaColor.statusGreen(isDark)
        case .failed: HimalayaColor.statusRed(isDark)
        case .neutral: HimalayaColor.textTertiary(isDark).opacity(0.65)
        }

        VStack(spacing: 0) {
            if showLeadingDivider { HimalayaRowDivider() }
            HStack(spacing: 10) {
                Circle().fill(dotColor).frame(width: 7, height: 7).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.title).font(.system(size: 13, weight: .medium))
                        .foregroundStyle(HimalayaColor.textPrimary(isDark)).lineLimit(1).truncationMode(.tail)
                    Text(subtitle).font(.system(size: 11.5)).monospacedDigit()
                        .foregroundStyle(HimalayaColor.textTertiary(isDark)).lineLimit(1).truncationMode(.tail)
                }
                Spacer(minLength: 8)
                if entry.canLoadIntoComposer {
                    let shape = RoundedRectangle(cornerRadius: HimalayaRadius.control, style: .continuous)
                    Button(action: onLoad) {
                        Text(loadLabel)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(isPipelineBusy ? HimalayaColor.textTertiary(isDark).opacity(HimalayaOpacity.disabled) : (isLoadHovered ? accent : HimalayaColor.textSecondary(isDark)))
                            .padding(.horizontal, 10)
                            .frame(minWidth: HimalayaHitTarget.minimum, minHeight: HimalayaHitTarget.minimum)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(HimalayaPressButtonStyle())
                    .himalayaKeyboardFocusRing(shape: shape)
                    .help(loadLabel)
                    .accessibilityLabel("\(loadLabel) \(entry.title)")
                    .disabled(isPipelineBusy)
                    .onHover { isLoadHovered = $0 }
                } else {
                    Text(takeoverBadge)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(HimalayaColor.textTertiary(isDark))
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(HimalayaColor.segmentedTrack(isDark), in: Capsule())
                }
            }
            .padding(.horizontal, 4)
            .frame(minHeight: 44)
        }
    }
}

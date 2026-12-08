import HimalayaCore
import HimalayaDesign
import SwiftUI

/// Up to 3 borderless 44-48pt recent-run rows below the stage card.
/// - `Load` triggers the 220ms token highlight hitstop.
/// - External takeover runs display a non-loadable "接管记录" badge.
struct ComputeRecentRunsView: View {
    @Bindable var viewModel: ComputeViewModel
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme

    var body: some View {
        let isDark = colorScheme == .dark
        let accentColor = theme.accent
        let visibleRows: [ComputeRecentRunRowModel] = viewModel.recentRuns.prefix(3).map { entry in
            ComputeRecentRunRowModel(
                entry: entry,
                subtitle: formattedSubtitle(for: entry)
            )
        }
        let isBusy = viewModel.pipelineMachine.isBusy
        let loadLabel = l10n.computeRecentLoad
        let takeoverBadge = l10n.computeRecentTakeoverBadge
        let onLoadEntry: @MainActor @Sendable (ComputeRunHistoryEntry) -> Void = { [viewModel] entry in
            viewModel.loadRecentRun(entry)
        }

        VStack(alignment: .leading, spacing: 2) {
            HimalayaSectionHeader(l10n.computeRecentRunsTitle)

            if visibleRows.isEmpty {
                Text(l10n.computeRecentEmpty)
                    .font(.system(size: 12.5))
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    .padding(.horizontal, 4)
                    .padding(.vertical, 8)
            } else {
                ForEach(visibleRows) { @Sendable row in
                    ComputeRecentRunRowView(
                        entry: row.entry,
                        subtitle: row.subtitle,
                        loadLabel: loadLabel,
                        takeoverBadge: takeoverBadge,
                        isPipelineBusy: isBusy,
                        isDark: isDark,
                        accent: accentColor
                    ) {
                        onLoadEntry(row.entry)
                    }
                }
            }
        }
    }

    private func formattedSubtitle(for entry: ComputeRunHistoryEntry) -> String {
        let timeStr = ComputeViewModel.formatClockHHMM(entry.startedAt)
        let durStr = ComputeViewModel.formatDuration(entry.durationSeconds)
        let costStr = String(format: "%.2f CU", entry.estimatedCostCU)
        let outcomeStr = l10n.computeOutcomeLabel(entry.outcome)
        return "\(timeStr) · \(durStr) · \(costStr) · \(outcomeStr)"
    }
}

private struct ComputeRecentRunRowModel: Identifiable, Sendable {
    let entry: ComputeRunHistoryEntry
    let subtitle: String
    var id: UUID { entry.id }
}

private struct ComputeRecentRunRowView: View {
    let entry: ComputeRunHistoryEntry
    let subtitle: String
    let loadLabel: String
    let takeoverBadge: String
    let isPipelineBusy: Bool
    let isDark: Bool
    let accent: Color
    let onLoad: @MainActor @Sendable () -> Void

    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    nonisolated init(
        entry: ComputeRunHistoryEntry,
        subtitle: String,
        loadLabel: String,
        takeoverBadge: String,
        isPipelineBusy: Bool,
        isDark: Bool,
        accent: Color,
        onLoad: @escaping @MainActor @Sendable () -> Void
    ) {
        self.entry = entry
        self.subtitle = subtitle
        self.loadLabel = loadLabel
        self.takeoverBadge = takeoverBadge
        self.isPipelineBusy = isPipelineBusy
        self.isDark = isDark
        self.accent = accent
        self.onLoad = onLoad
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)

        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                    .lineLimit(1)
                    .truncationMode(.tail)

                Text(subtitle)
                    .font(.system(size: 11.5))
                    .monospacedDigit()
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer(minLength: 8)

            if entry.canLoadIntoComposer {
                let buttonShape = RoundedRectangle(cornerRadius: HimalayaRadius.control, style: .continuous)
                Button(action: onLoad) {
                    Text(loadLabel)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(
                            isPipelineBusy
                                ? HimalayaColor.textTertiary(isDark).opacity(HimalayaOpacity.disabled)
                                : (isHovered ? accent : HimalayaColor.textSecondary(isDark))
                        )
                        .padding(.horizontal, 10)
                        .frame(minWidth: HimalayaHitTarget.minimum, minHeight: HimalayaHitTarget.minimum)
                        .overlay(
                            HimalayaFocusRing(shape: buttonShape, isVisible: isKeyboardFocused)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(HimalayaPressButtonStyle())
                .focusEffectDisabled()
                .focused($isFocused)
                .help(loadLabel)
                .accessibilityLabel("\(loadLabel) \(entry.title)")
                .disabled(isPipelineBusy)
                .onChange(of: isFocused) { _, focused in
                    isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
                }
            } else {
                Text(takeoverBadge)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(HimalayaColor.segmentedTrack(isDark), in: Capsule())
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .frame(minHeight: 44)
        .background(isHovered ? HimalayaColor.hoverNeutral(isDark) : Color.clear, in: shape)
        .onHover { isHovered = $0 }
    }
}

import HimalayaCore
import HimalayaDesign
import SwiftUI

/// Native in-app Release Notes sheet backed by fixed-height `HimalayaSheetChrome(size: .editor)`.
/// - Follows the configured update network policy via `AppUpdateViewModel.loadReleaseNotes(...)`.
/// - Gates spinner display behind `LeadingIndicatorSlot` (150ms perceived-latency threshold) and
///   exposes explicit `Cancel` while loading (liveness).
/// - Preserves last-known-good / staged release entries when offline (graceful degradation).
internal struct ReleaseNotesSheet: View {
    @Bindable var viewModel: AppUpdateViewModel
    let l10n: L10n
    let onClose: @MainActor () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme

    var body: some View {
        let isDark = colorScheme == .dark
        let accent = theme.accent
        let isLoading = viewModel.releaseNotesMachine.state.isLoading
        let errorMessage = viewModel.releaseNotesMachine.state.errorMessage
        let entries = viewModel.displayedReleaseNotes
        let currentVersion = AppSemanticVersion(parsing: viewModel.currentVersion)
        let latestVersion = entries.first?.version

        // Precompute L10n strings outside @Sendable ForEach for Universal x86_64 DisplayLink safety
        let currentBadgeText = l10n.releaseNotesCurrentBadge
        let latestBadgeText = l10n.releaseNotesLatestBadge
        let stageBadges = ReleaseNotesStageBadges(
            nightly: l10n.releaseStageBadge(.nightly),
            alpha: l10n.releaseStageBadge(.alpha),
            beta: l10n.releaseStageBadge(.beta),
            rc: l10n.releaseStageBadge(.rc)
        )
        let openVersionHelp = l10n.releaseNotesOpenVersionHelp
        let noDetailsText = l10n.releaseNotesNoDetails
        let openURLAction: @MainActor @Sendable (URL) -> Void = { url in
            viewModel.openReleaseURL(url)
        }

        HimalayaSheetChrome(
            title: l10n.releaseNotesTitle,
            systemImage: "doc.text",
            iconTone: .accent,
            size: .editor,
            cancelTitle: l10n.close,
            closeHelpText: l10n.close,
            onClose: {
                viewModel.cancelReleaseNotesLoad()
                onClose()
            },
            subheader: {
                HStack(spacing: 10) {
                    HStack(spacing: 6) {
                        Text(verbatim: "v\(viewModel.currentVersion)")
                            .font(.system(size: 12, weight: .semibold, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(HimalayaColor.textPrimary(isDark))
                        Text(l10n.releaseNotesCurrentBadge)
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(accent)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(accent.opacity(isDark ? 0.18 : 0.11), in: Capsule())

                        if viewModel.currentReleaseStage.isPrerelease {
                            HimalayaBadge(
                                l10n.releaseStageBadge(viewModel.currentReleaseStage),
                                tone: Self.stageBadgeTone(for: viewModel.currentReleaseStage),
                                monospaced: true
                            )
                        }
                    }

                    if !entries.isEmpty {
                        Text(verbatim: l10n.releaseNotesCountLabel(entries.count))
                            .font(.system(size: 11.5))
                            .monospacedDigit()
                            .foregroundStyle(HimalayaColor.textTertiary(isDark))
                            .lineLimit(1)
                    }

                    Spacer(minLength: 8)

                    if isLoading {
                        HimalayaSecondaryButton(
                            l10n.cancel,
                            systemImage: "xmark"
                        ) {
                            viewModel.cancelReleaseNotesLoad()
                        }
                    } else {
                        HimalayaSecondaryButton(
                            l10n.releaseNotesRefresh,
                            systemImage: "arrow.clockwise",
                            isLoading: isLoading
                        ) {
                            viewModel.loadReleaseNotes(force: true)
                        }
                    }
                }
            },
            leadingFooter: {
                HimalayaSecondaryButton(
                    l10n.openReleaseNotes,
                    systemImage: "arrow.up.right.square"
                ) {
                    viewModel.openReleasePage()
                }
            },
            primaryFooter: { EmptyView() }
        ) {
            if let errorMessage {
                HimalayaErrorCardView(
                    title: l10n.updateCheckFailedShort,
                    summary: errorMessage,
                    details: nil,
                    showDetailsLabel: l10n.showDetails,
                    hideDetailsLabel: l10n.hideDetails,
                    copyHelpText: l10n.copyError,
                    retryTitle: l10n.retry,
                    isRetrying: isLoading,
                    onRetry: {
                        viewModel.loadReleaseNotes(force: true)
                    }
                )
            }

            if entries.isEmpty {
                ConcentricCard {
                    HStack(spacing: 10) {
                        LeadingIndicatorSlot(
                            idleContent: .symbol(
                                name: "doc.text",
                                size: 13,
                                color: HimalayaColor.textTertiary(isDark)
                            ),
                            isLoading: isLoading,
                            isConfirmed: false,
                            checkmarkColor: HimalayaColor.statusGreen(isDark),
                            trailingSpacing: 2
                        )
                        Text(isLoading ? l10n.releaseNotesLoading : l10n.releaseNotesEmpty)
                            .font(.system(size: 12.5))
                            .foregroundStyle(HimalayaColor.textSecondary(isDark))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.vertical, 16)
                    .padding(.horizontal, 4)
                }
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(entries) { @Sendable entry in
                        ReleaseNoteEntryCardView(
                            entry: entry,
                            isCurrentVersion: currentVersion == entry.version,
                            isLatestVersion: latestVersion == entry.version,
                            currentBadgeText: currentBadgeText,
                            latestBadgeText: latestBadgeText,
                            stageBadges: stageBadges,
                            openVersionHelp: openVersionHelp,
                            noDetailsText: noDetailsText,
                            accent: accent,
                            isDark: isDark,
                            onOpenURL: openURLAction
                        )
                    }
                }
            }
        }
        .task {
            viewModel.loadReleaseNotes(force: false)
        }
        .onDisappear {
            viewModel.cancelReleaseNotesLoad()
        }
    }

    private static func stageBadgeTone(for stage: AppReleaseStage) -> HimalayaBadgeTone {
        switch stage {
        case .nightly, .alpha:
            return .amber
        case .beta, .rc:
            return .accent
        case .stable:
            return .neutral
        }
    }
}

private struct ReleaseNotesStageBadges: Sendable {
    let nightly: String
    let alpha: String
    let beta: String
    let rc: String

    nonisolated func label(for stage: AppReleaseStage) -> String? {
        switch stage {
        case .nightly: return nightly
        case .alpha: return alpha
        case .beta: return beta
        case .rc: return rc
        case .stable: return nil
        }
    }
}

private struct ReleaseNoteEntryCardView: View {
    let entry: ReleaseNoteEntry
    let isCurrentVersion: Bool
    let isLatestVersion: Bool
    let currentBadgeText: String
    let latestBadgeText: String
    let stageBadges: ReleaseNotesStageBadges
    let openVersionHelp: String
    let noDetailsText: String
    let accent: Color
    let isDark: Bool
    let onOpenURL: @MainActor @Sendable (URL) -> Void

    nonisolated init(
        entry: ReleaseNoteEntry,
        isCurrentVersion: Bool,
        isLatestVersion: Bool,
        currentBadgeText: String,
        latestBadgeText: String,
        stageBadges: ReleaseNotesStageBadges,
        openVersionHelp: String,
        noDetailsText: String,
        accent: Color,
        isDark: Bool,
        onOpenURL: @escaping @MainActor @Sendable (URL) -> Void
    ) {
        self.entry = entry
        self.isCurrentVersion = isCurrentVersion
        self.isLatestVersion = isLatestVersion
        self.currentBadgeText = currentBadgeText
        self.latestBadgeText = latestBadgeText
        self.stageBadges = stageBadges
        self.openVersionHelp = openVersionHelp
        self.noDetailsText = noDetailsText
        self.accent = accent
        self.isDark = isDark
        self.onOpenURL = onOpenURL
    }

    var body: some View {
        let lines = ReleaseNoteSectionParser.extractDisplayLines(from: entry.notes)

        ConcentricCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .center, spacing: 8) {
                    Text(verbatim: entry.tagName)
                        .font(.system(size: 13.5, weight: .semibold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(HimalayaColor.textPrimary(isDark))

                    if isCurrentVersion {
                        badgePill(currentBadgeText, tint: HimalayaColor.statusGreen(isDark))
                    } else if isLatestVersion {
                        badgePill(latestBadgeText, tint: accent)
                    }

                    if let stageLabel = stageBadges.label(for: entry.releaseStage) {
                        badgePill(
                            stageLabel,
                            tint: Self.stageBadgeTint(for: entry.releaseStage, isDark: isDark, accent: accent)
                        )
                    }

                    Spacer(minLength: 6)

                    if let day = entry.publishedDayLabel {
                        Text(verbatim: day)
                            .font(.system(size: 11.5, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    }

                    HimalayaIconButton(
                        systemImage: "arrow.up.right.square",
                        helpText: openVersionHelp
                    ) {
                        onOpenURL(entry.htmlURL)
                    }
                }

                HimalayaRowDivider()

                if lines.isEmpty {
                    Text(verbatim: noDetailsText)
                        .font(.system(size: 12))
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                        .padding(.vertical, 2)
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(lines) { @Sendable line in
                            ReleaseNoteLineRowView(line: line, accent: accent, isDark: isDark)
                        }
                    }
                }
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 4)
        }
    }

    private func badgePill(_ title: String, tint: Color) -> some View {
        Text(verbatim: title)
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(tint.opacity(isDark ? 0.18 : 0.11), in: Capsule())
    }

    private nonisolated static func stageBadgeTint(
        for stage: AppReleaseStage,
        isDark: Bool,
        accent: Color
    ) -> Color {
        switch stage {
        case .nightly, .alpha:
            return HimalayaColor.statusAmber(isDark)
        case .beta, .rc:
            return accent
        case .stable:
            return HimalayaColor.textSecondary(isDark)
        }
    }
}

private struct ReleaseNoteLineRowView: View {
    let line: ReleaseNoteLine
    let accent: Color
    let isDark: Bool

    nonisolated init(line: ReleaseNoteLine, accent: Color, isDark: Bool) {
        self.line = line
        self.accent = accent
        self.isDark = isDark
    }

    var body: some View {
        switch line.kind {
        case .sectionHeading:
            Text(verbatim: line.text)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(HimalayaColor.textPrimary(isDark))
                .padding(.top, 4)
        case .bullet:
            HStack(alignment: .top, spacing: 7) {
                Circle()
                    .fill(accent.opacity(0.8))
                    .frame(width: 4.5, height: 4.5)
                    .padding(.top, 6)
                    .accessibilityHidden(true)
                Text(verbatim: line.text)
                    .font(.system(size: 12))
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        case .paragraph:
            Text(verbatim: line.text)
                .font(.system(size: 12))
                .foregroundStyle(HimalayaColor.textSecondary(isDark))
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
    }
}

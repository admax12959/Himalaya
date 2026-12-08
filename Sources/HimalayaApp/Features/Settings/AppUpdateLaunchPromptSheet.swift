import Foundation
import HimalayaCore
import HimalayaDesign
import SwiftUI

// MARK: - Editorial Highlight Model & Pure Zero-ICU Parser

public struct UpdatePromptHighlightItem: Identifiable, Sendable, Equatable, Hashable {
    public let id: String
    public let title: String?
    public let detail: String

    public nonisolated init(id: String, title: String?, detail: String) {
        self.id = id
        self.title = title
        self.detail = detail
    }
}

public enum UpdatePromptHighlightParser {
    private static let leadSeparators: [String] = ["：", ": ", " — ", " - "]
    private static let maxLeadLength: Int = 36

    /// Extracts concise, borderless editorial highlights from GitHub Release markdown
    /// by reusing `ReleaseNoteSectionParser.extractDisplayLines(from:)`.
    public nonisolated static func extractHighlights(from rawNotes: String) -> [UpdatePromptHighlightItem] {
        let displayLines = ReleaseNoteSectionParser.extractDisplayLines(from: rawNotes)
        var items: [UpdatePromptHighlightItem] = []
        items.reserveCapacity(displayLines.count)

        for line in displayLines {
            switch line.kind {
            case .sectionHeading:
                continue
            case .bullet, .paragraph:
                let (title, detail) = splitLeadTitle(from: line.text)
                items.append(UpdatePromptHighlightItem(id: line.id, title: title, detail: detail))
            }
        }
        return items
    }

    /// Formats DMG byte size using pure arithmetic (zero ICU `NumberFormatter`).
    public nonisolated static func formatAssetSize(_ bytes: Int64) -> String? {
        guard bytes > 0 else { return nil }
        if bytes >= 1_048_576 {
            let megabytes = Double(bytes) / 1_048_576.0
            return String(format: "%.1f MB", megabytes)
        }
        let kilobytes = max(1, bytes / 1024)
        return "\(kilobytes) KB"
    }

    /// Infers target architecture label from asset filename with host architecture fallback.
    public nonisolated static func architectureLabel(for assetName: String) -> String {
        let lower = assetName.lowercased()
        if lower.contains("universal") {
            return "universal"
        }
        if lower.contains("arm64") {
            return "arm64"
        }
        if lower.contains("x86_64") || lower.contains("x64") {
            return "x86_64"
        }
        #if arch(arm64)
        return "arm64"
        #else
        return "x86_64"
        #endif
    }

    private nonisolated static func splitLeadTitle(from text: String) -> (String?, String) {
        for separator in leadSeparators {
            guard let range = text.range(of: separator) else { continue }
            let lead = text[..<range.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
            let rest = text[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
            if lead.count >= 2, lead.count <= maxLeadLength, !rest.isEmpty {
                return (lead, rest)
            }
        }
        return (nil, text)
    }
}

// MARK: - Next-Launch "New Version Available" Sheet (V2.1 Open Sanctuary)

/// Fixed-height (`520 x 460`) Open Sanctuary next-launch update sheet backed by `HimalayaSheetChrome(size: .standard)`.
///
/// Spatial & interaction guarantees:
/// - Zero box-in-box cards around release notes; borderless editorial highlights ledger with 3 concise
///   resting rows fitting cleanly inside the 310pt body viewport (zero resting scrollbars).
/// - Interactive Trust Pill backed by `PopoverHoverPhase` + `PopoverTriggerState` coyote-time popover.
/// - Physically isolated 2-step coyote-armed Skip button on the far left with hover-paused countdown,
///   pessimistic disk write (`LeadingIndicatorSlot` 150ms gate), and 420ms hitstop confirmation.
/// - Optimistic instant Remind Later (`Esc`) and honest primary CTA (`Restart & Update` vs `Download & Update`)
///   with in-place monotonic progress + `Cancel` liveness during download/staging.
public struct AppUpdateLaunchPromptSheet: View {
    @Bindable public var viewModel: AppUpdateViewModel
    public let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var isNotesExpanded = false

    private static let collapsedHighlightLimit = 3
    private static let collapsedHighlightLimitWithError = 2

    public init(viewModel: AppUpdateViewModel, l10n: L10n) {
        self.viewModel = viewModel
        self.l10n = l10n
    }

    public var body: some View {
        let isDark = colorScheme == .dark
        let increasedContrast = colorSchemeContrast == .increased
        let accent = theme.accent
        let release = viewModel.launchPromptRelease ?? viewModel.displayedRelease
        let targetTag = release?.tagName ?? viewModel.targetVersionTag ?? ""
        let isStagedReady = viewModel.isLaunchPromptStagedReady
        let isRelaunching = viewModel.isLaunchingRelaunchSwap || viewModel.isRelaunchScheduled
        let isTrustVerified = isStagedReady || isRelaunching
        let promptState = viewModel.launchPromptMachine.state
        let isSkipBusy = promptState.isPersistingSkip || promptState.isHitstopDismissing
        let isInFlightUpdate = viewModel.isDownloading || isRelaunching
        let isCloseLocked = promptState.isPersistingSkip || isRelaunching
        let notesExpanded = isNotesExpanded
        let inlineError = viewModel.launchPromptErrorMessage.flatMap { $0.isEmpty ? nil : $0 }
        let collapsedLimit = inlineError == nil ? Self.collapsedHighlightLimit : Self.collapsedHighlightLimitWithError
        let highlights: [UpdatePromptHighlightItem] = if let release {
            UpdatePromptHighlightParser.extractHighlights(from: release.notes)
        } else {
            []
        }
        let visibleHighlights = notesExpanded
            ? highlights
            : Array(highlights.prefix(collapsedLimit))
        let remainingHighlightCount = max(0, highlights.count - collapsedLimit)
        let publishedDay: String? = if let release {
            ReleaseNoteEntry(from: release).publishedDayLabel
        } else {
            nil
        }
        let assetSizeText: String? = if let release {
            UpdatePromptHighlightParser.formatAssetSize(release.dmgAsset.size)
        } else {
            nil
        }
        let archLabel: String = if let release {
            UpdatePromptHighlightParser.architectureLabel(for: release.dmgAsset.name)
        } else {
            "macOS"
        }
        let stageTitle: String = if let stage = viewModel.currentInstallStage {
            l10n.updateStageTitle(stage)
        } else {
            l10n.updateStageTitle(.downloading)
        }

        HimalayaSheetChrome(
            title: l10n.updatePromptTitle,
            systemImage: "arrow.down.circle",
            iconTone: isTrustVerified ? .green : .accent,
            size: .standard,
            cancelTitle: l10n.updatePromptRemindLater,
            closeHelpText: l10n.updatePromptRemindLater,
            isCloseDisabled: isCloseLocked,
            showsStatusStrip: isInFlightUpdate,
            onClose: handleRemindLater,
            statusStrip: {
                LaunchPromptProgressFooterView(
                    stageTitle: viewModel.isRelaunchScheduled ? l10n.updatePromptRelaunchScheduled : stageTitle,
                    percent: viewModel.displayProgressPercent,
                    fraction: viewModel.overallProgressFraction,
                    isIndeterminate: viewModel.isProgressIndeterminate,
                    isRelaunchScheduled: viewModel.isRelaunchScheduled,
                    accessibilityLabel: l10n.updateProgressAccessibilityLabel
                )
            },
            leadingFooter: {
                if !isInFlightUpdate {
                    SkipVersionCoyoteButton(
                        promptState: promptState,
                        targetTag: targetTag,
                        isDisabled: isInFlightUpdate,
                        l10n: l10n,
                        onArm: { viewModel.armSkipLaunchPrompt() },
                        onConfirm: { viewModel.confirmSkipLaunchPrompt() },
                        onHoverChanged: { hovering in
                            if hovering {
                                viewModel.pauseSkipArmTimer()
                            } else {
                                viewModel.resumeSkipArmTimer()
                            }
                        }
                    )
                }
            },
            primaryFooter: {
                if viewModel.isDownloading {
                    HimalayaSecondaryButton(
                        l10n.cancel,
                        systemImage: "xmark",
                        isDisabled: false
                    ) {
                        viewModel.cancelActiveUpdate()
                    }
                    .accessibilityLabel(l10n.cancelUpdate)
                } else if isRelaunching {
                    HimalayaPrimaryButton(
                        viewModel.isRelaunchScheduled ? l10n.updatePromptRestarting : l10n.updatePromptRestartNow,
                        systemImage: "arrow.clockwise.circle",
                        size: .standard,
                        isLoading: viewModel.isLaunchingRelaunchSwap,
                        isConfirmed: viewModel.isRelaunchScheduled,
                        isDisabled: true
                    ) {}
                } else {
                    HimalayaPrimaryButton(
                        isStagedReady ? l10n.updatePromptRestartNow : l10n.downloadAndUpdate,
                        systemImage: isStagedReady ? "arrow.clockwise.circle" : "arrow.down.circle",
                        size: .standard,
                        isDisabled: isSkipBusy || isInFlightUpdate || release == nil
                    ) {
                        viewModel.installOrRelaunchFromLaunchPrompt()
                    }
                    .keyboardShortcut(.defaultAction)
                }
            }
        ) {
            VStack(alignment: .leading, spacing: 0) {
                // Sculptural Version Hero (Asymmetrical Left-Aligned Reading Rail)
                HStack(alignment: .center, spacing: 14) {
                    UpdatePromptPeakEmblem(accent: accent, isDark: isDark, increasedContrast: increasedContrast)

                    VStack(alignment: .leading, spacing: 5) {
                        HStack(alignment: .center, spacing: 8) {
                            Text(verbatim: targetTag.isEmpty ? "Himalaya" : "Himalaya \(targetTag)")
                                .font(.system(size: 19, weight: .semibold))
                                .monospacedDigit()
                                .foregroundStyle(HimalayaColor.textPrimary(isDark))
                                .lineLimit(1)
                                .truncationMode(.tail)

                            if let release, release.releaseStage.isPrerelease {
                                HimalayaBadge(
                                    l10n.releaseStageBadge(release.releaseStage),
                                    tone: Self.stageBadgeTone(for: release.releaseStage),
                                    monospaced: true
                                )
                            }

                            UpdateLaunchTrustPillButton(
                                isStagedReady: isTrustVerified,
                                pillLabel: isTrustVerified
                                    ? l10n.updatePromptTrustVerified
                                    : ((release?.releaseStage.isPrerelease == true)
                                        ? l10n.updatePromptTrustPrereleaseAvailable
                                        : l10n.updatePromptTrustAvailable),
                                helpText: l10n.updatePromptTrustHelp,
                                popoverTitle: l10n.updatePromptTrustPopoverTitle,
                                popoverBody: isTrustVerified
                                    ? l10n.updatePromptTrustPopoverVerifiedBody
                                    : l10n.updatePromptTrustPopoverAvailableBody,
                                archLabel: archLabel,
                                assetSizeText: assetSizeText,
                                publishedDay: publishedDay
                            )
                        }

                        // Calm Monospaced Delta Trail
                        HStack(spacing: 6) {
                            Text(verbatim: "v\(viewModel.currentVersion)")
                                .foregroundStyle(HimalayaColor.textSecondary(isDark))
                            Text(verbatim: "→")
                                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                            Text(verbatim: targetTag)
                                .fontWeight(.medium)
                                .foregroundStyle(HimalayaColor.textPrimary(isDark))
                            if let publishedDay {
                                Text(verbatim: "·")
                                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                                Text(verbatim: publishedDay)
                                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
                            }
                            if let assetSizeText {
                                Text(verbatim: "·")
                                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                                Text(verbatim: assetSizeText)
                                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
                            }
                        }
                        .font(.system(size: 11.5, design: .monospaced))
                        .monospacedDigit()
                        .lineLimit(1)
                        .truncationMode(.tail)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.bottom, 16)

                // Hairline Breathing Divider (Zero Box-in-Box Cards)
                Rectangle()
                    .fill(HimalayaColor.borderSubtle(isDark, increasedContrast: increasedContrast))
                    .frame(height: 1)

                // Quiet Borderless Editorial Highlights Ledger
                VStack(alignment: .leading, spacing: 12) {
                    HStack(alignment: .center, spacing: 8) {
                        Text(l10n.updatePromptHighlightsHeading)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(HimalayaColor.textSecondary(isDark))

                        Spacer(minLength: 8)

                        UpdatePromptExternalLinkButton(
                            title: l10n.updatePromptFullChangelog,
                            helpText: l10n.openReleaseNotes
                        ) {
                            if let url = release?.htmlURL {
                                viewModel.openReleaseURL(url)
                            } else {
                                viewModel.openReleasePage()
                            }
                        }
                    }

                    if visibleHighlights.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(l10n.updatePromptFallbackTitle)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(HimalayaColor.textPrimary(isDark))
                            Text(l10n.updatePromptFallbackBody)
                                .font(.system(size: 12))
                                .foregroundStyle(HimalayaColor.textSecondary(isDark))
                                .lineSpacing(2.5)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(.vertical, 8)
                    } else {
                        VStack(alignment: .leading, spacing: notesExpanded ? 11 : 9) {
                            ForEach(visibleHighlights) { @Sendable item in
                                UpdatePromptHighlightRow(
                                    item: item,
                                    isExpanded: notesExpanded,
                                    accent: accent,
                                    isDark: isDark
                                )
                            }
                        }

                        if remainingHighlightCount > 0 {
                            UpdatePromptDisclosureButton(
                                title: isNotesExpanded
                                    ? l10n.updatePromptCollapseMore
                                    : l10n.updatePromptExpandMore(remainingHighlightCount),
                                isExpanded: isNotesExpanded
                            ) {
                                withAnimation(HimalayaMotion.standard(reduceMotion: reduceMotion)) {
                                    isNotesExpanded.toggle()
                                }
                            }
                            .padding(.top, 2)
                        }
                    }

                    if let inlineError {
                        UpdatePromptInlineErrorBanner(
                            message: inlineError,
                            dismissHelpText: l10n.dismiss,
                            onDismiss: { viewModel.clearLaunchPromptError() }
                        )
                        .padding(.top, 4)
                    }
                }
                .padding(.top, 16)
            }
        }
        .onDisappear {
            if viewModel.launchPromptMachine.state.isArmingSkip {
                viewModel.disarmSkipLaunchPrompt()
            }
        }
    }

    private func handleRemindLater() {
        viewModel.remindLaterLaunchPrompt()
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

// MARK: - Sculptural Peak Emblem

private struct UpdatePromptPeakEmblem: View {
    let accent: Color
    let isDark: Bool
    let increasedContrast: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        ZStack {
            shape
                .fill(
                    LinearGradient(
                        colors: [
                            accent.opacity(isDark ? 0.22 : 0.14),
                            HimalayaColor.canvas(isDark)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
            shape
                .strokeBorder(
                    HimalayaColor.borderSubtle(isDark, increasedContrast: increasedContrast),
                    lineWidth: 1
                )
            HimalayaPeakMark(style: .hero, size: 24)
        }
        .frame(width: 44, height: 44)
        .accessibilityHidden(true)
    }
}

// MARK: - Borderless Editorial Highlight Row (DisplayLink @Sendable Safe)

private struct UpdatePromptHighlightRow: View {
    let item: UpdatePromptHighlightItem
    let isExpanded: Bool
    let accent: Color
    let isDark: Bool

    nonisolated init(
        item: UpdatePromptHighlightItem,
        isExpanded: Bool,
        accent: Color,
        isDark: Bool
    ) {
        self.item = item
        self.isExpanded = isExpanded
        self.accent = accent
        self.isDark = isDark
    }

    var body: some View {
        HStack(alignment: .top, spacing: 9) {
            Circle()
                .fill(accent.opacity(0.82))
                .frame(width: 5, height: 5)
                .padding(.top, 6)
                .accessibilityHidden(true)

            if let title = item.title {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: title)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(HimalayaColor.textPrimary(isDark))
                        .lineLimit(isExpanded ? nil : 1)
                        .truncationMode(.tail)
                    Text(verbatim: item.detail)
                        .font(.system(size: 12))
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                        .lineSpacing(2)
                        .lineLimit(isExpanded ? nil : 1)
                        .truncationMode(.tail)
                        .fixedSize(horizontal: false, vertical: isExpanded)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Text(verbatim: item.detail)
                    .font(.system(size: 12.5))
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                    .lineSpacing(2)
                    .lineLimit(isExpanded ? nil : 2)
                    .truncationMode(.tail)
                    .fixedSize(horizontal: false, vertical: isExpanded)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

// MARK: - Coyote-Time Interactive Trust Pill (PopoverHoverPhase + PopoverTriggerState)

private struct UpdateLaunchTrustPillButton: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let isStagedReady: Bool
    let pillLabel: String
    let helpText: String
    let popoverTitle: String
    let popoverBody: String
    let archLabel: String
    let assetSizeText: String?
    let publishedDay: String?

    @State private var triggerState: PopoverTriggerState = .idle
    @State private var hoverPhase: PopoverHoverPhase = .idle
    @State private var hoverTimerTask: Task<Void, Never>?
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    var body: some View {
        let isDark = colorScheme == .dark
        let increasedContrast = colorSchemeContrast == .increased
        let tint = isStagedReady ? HimalayaColor.statusGreen(isDark) : theme.accent
        let shape = Capsule(style: .circular)
        let activeHighlight = hoverPhase.isHoveringTrigger || triggerState.isPresented

        Button(action: handleClick) {
            HStack(spacing: 5) {
                Circle()
                    .fill(tint)
                    .frame(width: 5.5, height: 5.5)
                    .accessibilityHidden(true)
                Text(verbatim: pillLabel)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(tint)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, 9)
            .frame(height: HimalayaControlHeight.badge)
            .background(
                tint.opacity(activeHighlight ? (isDark ? 0.24 : 0.16) : (isDark ? 0.16 : 0.11)),
                in: shape
            )
            .overlay(
                ZStack {
                    shape.strokeBorder(
                        tint.opacity(activeHighlight ? (isDark ? 0.48 : 0.36) : (increasedContrast ? 0.42 : 0.24)),
                        lineWidth: 1
                    )
                    HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused)
                }
            )
            .contentShape(shape)
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .focusEffectDisabled()
        .focused($isFocused)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: activeHighlight)
        .accessibilityLabel("\(pillLabel). \(helpText)")
        .help(helpText)
        .onHover { hovering in
            guard triggerState != .pinnedByClick else { return }
            applyHoverEvent(.triggerHoverChanged(hovering))
        }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
        .onChange(of: triggerState) { _, newState in
            if newState == .idle {
                applyHoverEvent(.reset)
            }
        }
        .onDisappear {
            hoverTimerTask?.cancel()
            hoverTimerTask = nil
            hoverPhase = .idle
        }
        .popover(isPresented: $triggerState.isPresented, arrowEdge: .bottom) {
            UpdateLaunchTrustPopoverContent(
                title: popoverTitle,
                bodyText: popoverBody,
                isVerified: isStagedReady,
                archLabel: archLabel,
                assetSizeText: assetSizeText,
                publishedDay: publishedDay
            )
            .onHover { hovering in
                guard triggerState != .pinnedByClick else { return }
                applyHoverEvent(.popoverHoverChanged(hovering))
            }
        }
    }

    private func handleClick() {
        HimalayaHaptics.tap()
        hoverTimerTask?.cancel()
        hoverTimerTask = nil
        hoverPhase = .idle
        triggerState.handle(.clickToggled)
    }

    private func applyHoverEvent(_ event: PopoverHoverEvent) {
        let effects = hoverPhase.transition(event)
        for effect in effects {
            switch effect {
            case .none:
                break
            case .cancelTimer:
                hoverTimerTask?.cancel()
                hoverTimerTask = nil
            case .scheduleOpenTimer:
                hoverTimerTask?.cancel()
                hoverTimerTask = Task { @MainActor in
                    do {
                        try await Task.sleep(for: .milliseconds(PopoverHoverPhase.hoverOpenDelayMs))
                    } catch {
                        return
                    }
                    guard !Task.isCancelled, triggerState != .pinnedByClick else { return }
                    applyHoverEvent(.openTimerFired)
                }
            case .scheduleCloseTimer:
                hoverTimerTask?.cancel()
                hoverTimerTask = Task { @MainActor in
                    do {
                        try await Task.sleep(for: .milliseconds(PopoverHoverPhase.hoverCloseGraceMs))
                    } catch {
                        return
                    }
                    guard !Task.isCancelled, triggerState != .pinnedByClick else { return }
                    applyHoverEvent(.closeTimerFired)
                }
            case .emitTrigger(let triggerEvent):
                triggerState.handle(triggerEvent)
            }
        }
    }
}

private struct UpdateLaunchTrustPopoverContent: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.himalayaTheme) private var theme

    let title: String
    let bodyText: String
    let isVerified: Bool
    let archLabel: String
    let assetSizeText: String?
    let publishedDay: String?

    var body: some View {
        let isDark = colorScheme == .dark
        let increasedContrast = colorSchemeContrast == .increased
        let badgeTint = isVerified ? HimalayaColor.statusGreen(isDark) : theme.accent

        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 8) {
                Text(verbatim: title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))

                Spacer(minLength: 6)

                HStack(spacing: 4) {
                    if isVerified {
                        HimalayaIcon("checkmark.seal.fill", size: 10.5)
                            .accessibilityHidden(true)
                    }
                    Text(verbatim: "SHA-256")
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                }
                .foregroundStyle(badgeTint)
            }

            Text(verbatim: bodyText)
                .font(.system(size: 11.5))
                .foregroundStyle(HimalayaColor.textSecondary(isDark))
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)

            Rectangle()
                .fill(HimalayaColor.borderSubtle(isDark, increasedContrast: increasedContrast))
                .frame(height: 1)

            HStack(spacing: 6) {
                Text(verbatim: "\(archLabel) · DMG")
                Spacer(minLength: 6)
                if let assetSizeText, let publishedDay {
                    Text(verbatim: "\(assetSizeText) · \(publishedDay)")
                } else if let assetSizeText {
                    Text(verbatim: assetSizeText)
                } else if let publishedDay {
                    Text(verbatim: publishedDay)
                }
            }
            .font(.system(size: 10.5, design: .monospaced))
            .monospacedDigit()
            .foregroundStyle(HimalayaColor.textTertiary(isDark))
        }
        .padding(14)
        .frame(width: 280, alignment: .leading)
    }
}

// MARK: - Quiet Text Action Controls (Full Changelog + Inline Disclosure)

private struct UpdatePromptExternalLinkButton: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let title: String
    let helpText: String
    let action: () -> Void

    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    var body: some View {
        let isDark = colorScheme == .dark
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)

        Button(action: triggerAction) {
            HStack(spacing: 3) {
                Text(verbatim: title)
                    .font(.system(size: 11.5, weight: .medium))
                HimalayaIcon("arrow.up.right", size: 10)
                    .accessibilityHidden(true)
            }
            .foregroundStyle(isHovered ? HimalayaColor.textPrimary(isDark) : HimalayaColor.textSecondary(isDark))
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(isHovered ? HimalayaColor.hoverNeutral(isDark) : Color.clear, in: shape)
            .overlay(HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused))
            .contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .focusEffectDisabled()
        .focused($isFocused)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isHovered)
        .help(helpText)
        .accessibilityLabel(helpText)
        .onHover { isHovered = $0 }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }

    private func triggerAction() {
        HimalayaHaptics.tap()
        action()
    }
}

private struct UpdatePromptDisclosureButton: View {
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let title: String
    let isExpanded: Bool
    let action: () -> Void

    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)

        Button(action: triggerAction) {
            HStack(spacing: 4) {
                Text(verbatim: title)
                    .font(.system(size: 12, weight: .medium))
                HimalayaIcon(isExpanded ? "chevron.up" : "chevron.down", size: 10)
                    .accessibilityHidden(true)
            }
            .foregroundStyle(theme.accent.opacity(isHovered ? 0.80 : 1.0))
            .padding(.vertical, 2)
            .overlay(HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused))
            .contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .focusEffectDisabled()
        .focused($isFocused)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isHovered)
        .onHover { isHovered = $0 }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }

    private func triggerAction() {
        HimalayaHaptics.tap()
        action()
    }
}

// MARK: - Inline Pessimistic Rollback Error Banner

private struct UpdatePromptInlineErrorBanner: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    let message: String
    let dismissHelpText: String
    let onDismiss: () -> Void

    var body: some View {
        let isDark = colorScheme == .dark
        let increasedContrast = colorSchemeContrast == .increased
        let red = HimalayaColor.statusRed(isDark)
        let shape = RoundedRectangle(cornerRadius: HimalayaRadius.cardInner, style: .continuous)

        HStack(alignment: .center, spacing: 8) {
            HimalayaIcon("exclamationmark.triangle.fill", size: 12)
                .foregroundStyle(red)
                .accessibilityHidden(true)

            Text(verbatim: message)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(red)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)

            HimalayaIconButton(
                systemImage: "xmark",
                helpText: dismissHelpText,
                action: onDismiss
            )
        }
        .padding(.leading, 10)
        .padding(.trailing, 4)
        .padding(.vertical, 4)
        .background(red.opacity(isDark ? 0.14 : 0.08), in: shape)
        .overlay(
            shape.strokeBorder(
                red.opacity(increasedContrast ? 0.52 : (isDark ? 0.34 : 0.24)),
                lineWidth: 1
            )
        )
    }
}

// MARK: - Physically Isolated 2-Step Coyote-Armed Skip Button (Hitstop + 150ms Gate)

private struct SkipVersionCoyoteButton: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let promptState: AppUpdateLaunchPromptMachine.State
    let targetTag: String
    let isDisabled: Bool
    let l10n: L10n
    let onArm: () -> Void
    let onConfirm: () -> Void
    let onHoverChanged: (Bool) -> Void

    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @State private var countdownFraction: CGFloat = 1.0
    @State private var lastArmedGeneration: UInt64 = 0
    @FocusState private var isFocused: Bool

    private var armKey: String {
        if case .armingSkip(_, let armGen, let isHoverPaused) = promptState {
            return "armed-\(armGen)-\(isHoverPaused)"
        }
        return "idle"
    }

    var body: some View {
        let isDark = colorScheme == .dark
        let increasedContrast = colorSchemeContrast == .increased
        let amber = HimalayaColor.statusAmber(isDark)
        let green = HimalayaColor.statusGreen(isDark)
        let shape = RoundedRectangle(cornerRadius: HimalayaRadius.control, style: .continuous)

        let isArmed = promptState.isArmingSkip
        let isPersisting = promptState.isPersistingSkip
        let isConfirmed = promptState.isHitstopDismissing
        let isInteractive = !isDisabled && !isPersisting && !isConfirmed
        let effectiveHovered = isHovered && isInteractive

        let title: String = {
            if isConfirmed {
                return l10n.updatePromptSkippedConfirmed(targetTag)
            }
            if isPersisting {
                return l10n.updatePromptPersistingSkip
            }
            if isArmed {
                return l10n.updatePromptConfirmSkip(targetTag)
            }
            return l10n.updatePromptSkipVersion
        }()

        let fgColor: Color = {
            if isConfirmed { return green }
            if isArmed { return amber }
            if isPersisting { return HimalayaColor.textSecondary(isDark) }
            return effectiveHovered ? HimalayaColor.textPrimary(isDark) : HimalayaColor.textSecondary(isDark)
        }()

        let bgColor: Color = {
            if isConfirmed { return green.opacity(isDark ? 0.18 : 0.12) }
            if isArmed { return amber.opacity(effectiveHovered ? (isDark ? 0.22 : 0.16) : (isDark ? 0.16 : 0.11)) }
            if isPersisting { return HimalayaColor.segmentedTrack(isDark) }
            return effectiveHovered ? HimalayaColor.hoverNeutral(isDark) : Color.clear
        }()

        let borderColor: Color = {
            if isConfirmed { return green.opacity(isDark ? 0.40 : 0.30) }
            if isArmed { return amber.opacity(increasedContrast ? 0.55 : (isDark ? 0.42 : 0.32)) }
            return Color.clear
        }()

        Button(action: handleTap) {
            HStack(spacing: 0) {
                LeadingIndicatorSlot(
                    idleContent: .none,
                    isLoading: isPersisting,
                    isConfirmed: isConfirmed,
                    checkmarkSize: 12,
                    checkmarkColor: green,
                    spinnerTint: HimalayaColor.textSecondary(isDark),
                    trailingSpacing: 6
                )
                Text(verbatim: title)
                    .font(.system(size: 12.5, weight: (isArmed || isConfirmed) ? .semibold : .medium))
                    .foregroundStyle(fgColor)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, isArmed || isPersisting || isConfirmed ? 11 : 9)
            .frame(height: HimalayaControlHeight.standard)
            .background(bgColor, in: shape)
            .overlay(alignment: .bottomLeading) {
                if isArmed {
                    GeometryReader { proxy in
                        Rectangle()
                            .fill(amber.opacity(isDark ? 0.72 : 0.62))
                            .frame(width: max(0, proxy.size.width * countdownFraction), height: 2)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                    }
                    .clipShape(shape)
                    .allowsHitTesting(false)
                }
            }
            .overlay(
                ZStack {
                    shape.strokeBorder(borderColor, lineWidth: 1)
                    HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused)
                }
            )
            .frame(minHeight: HimalayaHitTarget.minimum)
            .contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .focusEffectDisabled()
        .focused($isFocused)
        .disabled(!isInteractive)
        .opacity(isDisabled && !isPersisting && !isConfirmed ? HimalayaOpacity.disabled : 1.0)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: promptState)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: effectiveHovered)
        .help(l10n.updatePromptSkipVersionHelp)
        .accessibilityLabel(title)
        .onHover { hovering in
            isHovered = hovering && isInteractive
            onHoverChanged(hovering)
        }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
        .onChange(of: armKey) { _, _ in
            syncCountdownBar()
        }
        .onAppear {
            syncCountdownBar()
        }
    }

    private func handleTap() {
        switch promptState {
        case .armingSkip:
            HimalayaHaptics.snap()
            onConfirm()
        case .presented:
            HimalayaHaptics.tap()
            onArm()
            if isHovered {
                onHoverChanged(true)
            }
        default:
            break
        }
    }

    private func syncCountdownBar() {
        guard case .armingSkip(_, let armGen, let isHoverPaused) = promptState else {
            lastArmedGeneration = 0
            countdownFraction = 1.0
            return
        }
        let isNewlyArmed = armGen != lastArmedGeneration
        lastArmedGeneration = armGen

        if reduceMotion {
            countdownFraction = 1.0
            return
        }
        if isHoverPaused {
            withAnimation(HimalayaMotion.fast(reduceMotion: reduceMotion)) {
                countdownFraction = 1.0
            }
            return
        }
        countdownFraction = 1.0
        let duration = isNewlyArmed
            ? AppUpdateViewModel.skipArmInitialDuration
            : AppUpdateViewModel.skipArmCoyoteDuration
        withAnimation(.linear(duration: duration)) {
            countdownFraction = 0.0
        }
    }
}

// MARK: - Standalone Full-Width Progress Strip (Above Footer, Spacious macOS Hierarchy)

private struct LaunchPromptProgressFooterView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.controlActiveState) private var controlActiveState

    let stageTitle: String
    let percent: Int
    let fraction: Double
    let isIndeterminate: Bool
    let isRelaunchScheduled: Bool
    let accessibilityLabel: String

    var body: some View {
        let isDark = colorScheme == .dark
        let increasedContrast = colorSchemeContrast == .increased
        let surfaceColor = HimalayaColor.sidebarSurface(isDark)
        let trackColor = isDark
            ? Color.white.opacity(increasedContrast ? 0.18 : 0.09)
            : Color.black.opacity(increasedContrast ? 0.16 : 0.075)
        let fillColor = isRelaunchScheduled ? HimalayaColor.statusGreen(isDark) : theme.accent
        let clampedFraction = min(max(fraction, 0.0), 1.0)
        let pauseMotion = reduceMotion || controlActiveState == .inactive

        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 8) {
                Circle()
                    .fill(fillColor)
                    .frame(width: 6, height: 6)
                    .accessibilityHidden(true)

                Text(verbatim: stageTitle)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 12)

                Text(verbatim: "\(percent)%")
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .monospacedDigit()
                    .contentTransition(reduceMotion ? .identity : .numericText())
                    .foregroundStyle(
                        isRelaunchScheduled
                            ? HimalayaColor.statusGreen(isDark)
                            : HimalayaColor.textSecondary(isDark)
                    )
            }

            GeometryReader { proxy in
                let barWidth = max(0, proxy.size.width * clampedFraction)
                ZStack(alignment: .leading) {
                    Capsule(style: .circular)
                        .fill(trackColor)

                    if isIndeterminate {
                        LaunchPromptIndeterminateFill(fillColor: fillColor, pauseMotion: pauseMotion)
                    } else {
                        Capsule(style: .circular)
                            .fill(fillColor)
                            .frame(width: barWidth)
                            .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: clampedFraction)
                    }
                }
            }
            .frame(height: 4)
        }
        .padding(.horizontal, HimalayaSheetChromeMetrics.horizontalPadding)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(surfaceColor)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue("\(percent)%")
        .accessibilityAddTraits(.updatesFrequently)
    }
}

private struct LaunchPromptIndeterminateFill: View {
    let fillColor: Color
    let pauseMotion: Bool

    @State private var atTrailingEdge = false

    var body: some View {
        if pauseMotion {
            Capsule(style: .circular)
                .fill(fillColor.opacity(0.45))
        } else {
            GeometryReader { proxy in
                let width = proxy.size.width
                let capsuleWidth = min(width, max(32, width * 0.30))
                let maxOffset = max(0, width - capsuleWidth)
                Capsule(style: .circular)
                    .fill(fillColor)
                    .frame(width: capsuleWidth)
                    .offset(x: atTrailingEdge ? maxOffset : 0)
                    .onAppear {
                        atTrailingEdge = false
                        withAnimation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true)) {
                            atTrailingEdge = true
                        }
                    }
                    .onDisappear {
                        atTrailingEdge = false
                    }
            }
            .clipShape(Capsule(style: .circular))
        }
    }
}

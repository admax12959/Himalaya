public import SwiftUI
import AppKit

// MARK: - 1. Standardized Empty State (Initial vs Filtered)

public enum HimalayaEmptyStateKind: Sendable, Equatable {
    case initial
    case filtered
}

public struct HimalayaEmptyStateView<Icon: View>: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    public let kind: HimalayaEmptyStateKind
    public let title: String
    public let message: String?
    public let actionTitle: String?
    public let actionSystemImage: String?
    public let action: (() -> Void)?
    private let icon: Icon

    public init(
        kind: HimalayaEmptyStateKind = .initial,
        title: String,
        message: String? = nil,
        actionTitle: String? = nil,
        actionSystemImage: String? = nil,
        action: (() -> Void)? = nil,
        @ViewBuilder icon: () -> Icon
    ) {
        self.kind = kind
        self.title = title
        self.message = message
        self.actionTitle = actionTitle
        self.actionSystemImage = actionSystemImage
        self.action = action
        self.icon = icon()
    }

    public var body: some View {
        let isDark = colorScheme == .dark
        let increasedContrast = colorSchemeContrast == .increased
        let badgeShape = RoundedRectangle(cornerRadius: 10, style: .continuous)

        VStack(spacing: 10) {
            ZStack {
                badgeShape
                    .fill(HimalayaColor.segmentedTrack(isDark))
                    .overlay(
                        badgeShape.strokeBorder(
                            HimalayaColor.borderSubtle(isDark, increasedContrast: increasedContrast),
                            lineWidth: 1
                        )
                        .allowsHitTesting(false)
                    )
                icon
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
            }
            .frame(width: 40, height: 40)
            .accessibilityHidden(true)

            VStack(spacing: 4) {
                Text(title)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                    .multilineTextAlignment(.center)

                if let message, !message.isEmpty {
                    Text(message)
                        .font(.system(size: 12))
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                        .multilineTextAlignment(.center)
                        .lineLimit(3)
                        .frame(maxWidth: 360)
                }
            }

            if let actionTitle, let action {
                if kind == .filtered {
                    HimalayaPrimaryButton(
                        actionTitle,
                        systemImage: actionSystemImage ?? "line.3.horizontal.decrease.circle",
                        action: action
                    )
                    .padding(.top, 4)
                } else {
                    HimalayaSecondaryButton(
                        actionTitle,
                        systemImage: actionSystemImage,
                        action: action
                    )
                    .padding(.top, 4)
                }
            }
        }
        .padding(.vertical, 28)
        .padding(.horizontal, 20)
        .frame(maxWidth: .infinity)
    }
}

extension HimalayaEmptyStateView where Icon == HimalayaIcon {
    public init(
        kind: HimalayaEmptyStateKind = .initial,
        systemImage: String,
        title: String,
        message: String? = nil,
        actionTitle: String? = nil,
        actionSystemImage: String? = nil,
        action: (() -> Void)? = nil
    ) {
        self.init(
            kind: kind,
            title: title,
            message: message,
            actionTitle: actionTitle,
            actionSystemImage: actionSystemImage,
            action: action
        ) {
            HimalayaIcon(systemImage, size: 17)
        }
    }
}

// MARK: - 2. Standardized Error Card (2-3 Line Preview + Expandable Selectable Details + Copy + Retry)

public struct HimalayaErrorCardView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public let title: String?
    public let summary: String
    public let details: String?
    public let showDetailsLabel: String
    public let hideDetailsLabel: String
    public let copyHelpText: String
    public let retryTitle: String?
    public let isRetrying: Bool
    public let onCopy: (() -> Void)?
    public let onRetry: (() -> Void)?

    @State private var detailsPhase: DetailsPhase = .collapsed
    @State private var copyPhase: CopyPhase = .idle
    @State private var copyResetTask: Task<Void, Never>?

    private enum DetailsPhase: Equatable, Sendable {
        case collapsed
        case expanded
    }

    private enum CopyPhase: Equatable, Sendable {
        case idle
        case confirmed
    }

    public init(
        title: String? = nil,
        summary: String,
        details: String? = nil,
        showDetailsLabel: String = "Show details",
        hideDetailsLabel: String = "Hide details",
        copyHelpText: String = "Copy error",
        retryTitle: String? = nil,
        isRetrying: Bool = false,
        onCopy: (() -> Void)? = nil,
        onRetry: (() -> Void)? = nil
    ) {
        self.title = title
        self.summary = summary
        self.details = details
        self.showDetailsLabel = showDetailsLabel
        self.hideDetailsLabel = hideDetailsLabel
        self.copyHelpText = copyHelpText
        self.retryTitle = retryTitle
        self.isRetrying = isRetrying
        self.onCopy = onCopy
        self.onRetry = onRetry
    }

    public nonisolated static let inlineExpandCharacterThreshold: Int = 120

    public enum ExpandableMode: Equatable, Sendable {
        case none
        case expandSummaryInPlace
        case separateDetailsBox(String)
    }

    public struct ContentResolution: Equatable, Sendable {
        public let mode: ExpandableMode
        public let copyPayload: String

        public var canExpand: Bool {
            mode != .none
        }
    }

    /// Resolves progressive-disclosure expansion and deduplicated clipboard payload:
    /// - Distinct non-empty `details` renders in an expandable monospaced detail box.
    /// - When `details` is `nil`/empty or duplicates `summary`, long (`> 120` chars) or multi-line
    ///   summaries still expand in-place without duplicating text or silently truncating at 3 lines.
    public nonisolated static func resolveContent(
        summary: String,
        details: String?
    ) -> ContentResolution {
        let trimmedSummary = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedDetails = details?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let details, let trimmedDetails, !trimmedDetails.isEmpty, trimmedDetails != trimmedSummary {
            let payload = trimmedSummary.isEmpty ? details : "\(summary)\n\n\(details)"
            return ContentResolution(
                mode: .separateDetailsBox(details),
                copyPayload: payload
            )
        }

        let isLongOrMultilineSummary = trimmedSummary.count > inlineExpandCharacterThreshold
            || summary.contains("\n")
            || summary.contains("\r")
        if isLongOrMultilineSummary {
            return ContentResolution(
                mode: .expandSummaryInPlace,
                copyPayload: summary
            )
        }

        return ContentResolution(
            mode: .none,
            copyPayload: summary
        )
    }

    public var body: some View {
        let isDark = colorScheme == .dark
        let increasedContrast = colorSchemeContrast == .increased
        let red = HimalayaColor.statusRed(isDark)
        let cardShape = RoundedRectangle(cornerRadius: HimalayaRadius.control + 3, style: .continuous)
        let codeShape = RoundedRectangle(cornerRadius: HimalayaRadius.cardInner, style: .continuous)
        let resolution = Self.resolveContent(summary: summary, details: details)
        let hasDetails = !(details?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        let isExpandedInPlace = detailsPhase == .expanded && resolution.mode == .expandSummaryInPlace

        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 10) {
                HimalayaIcon("exclamationmark.triangle.fill", size: 13)
                    .foregroundStyle(red)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 3) {
                    if let title, !title.isEmpty {
                        Text(title)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(HimalayaColor.textPrimary(isDark))
                            .lineLimit(1)
                    }
                    if isExpandedInPlace {
                        Text(summary)
                            .font(.system(size: 12.5))
                            .foregroundStyle(HimalayaColor.textPrimary(isDark))
                            .lineSpacing(2)
                            .lineLimit(nil)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        Text(summary)
                            .font(.system(size: 12.5))
                            .foregroundStyle(HimalayaColor.textPrimary(isDark))
                            .lineSpacing(2)
                            .lineLimit(3)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                if hasDetails {
                    Spacer(minLength: 6)

                    HimalayaIconButton(
                        systemImage: "doc.on.doc",
                        helpText: copyHelpText,
                        isConfirmed: copyPhase == .confirmed,
                        action: performCopy
                    )
                }
            }

            if resolution.canExpand || (retryTitle != nil && onRetry != nil) {
                HStack(spacing: 8) {
                    if resolution.canExpand {
                        HimalayaSecondaryButton(
                            detailsPhase == .expanded ? hideDetailsLabel : showDetailsLabel,
                            systemImage: detailsPhase == .expanded ? "chevron.up" : "chevron.down",
                            action: toggleDetails
                        )
                    }

                    Spacer(minLength: 4)

                    if let retryTitle, let onRetry {
                        HimalayaSecondaryButton(
                            retryTitle,
                            systemImage: "arrow.clockwise",
                            isLoading: isRetrying,
                            action: onRetry
                        )
                    }
                }
            }

            if detailsPhase == .expanded, case .separateDetailsBox(let detailText) = resolution.mode {
                HimalayaScrollView(.vertical, indicators: .overlay) {
                    Text(verbatim: detailText)
                        .font(.system(size: 11.5, weight: .regular, design: .monospaced))
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                }
                .frame(maxHeight: 140)
                .background(HimalayaColor.inputSurface(isDark), in: codeShape)
                .overlay(
                    codeShape.strokeBorder(
                        HimalayaColor.borderSubtle(isDark, increasedContrast: increasedContrast),
                        lineWidth: 1
                    )
                    .allowsHitTesting(false)
                )
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(red.opacity(isDark ? 0.12 : 0.06), in: cardShape)
        .overlay(
            cardShape.strokeBorder(
                red.opacity(increasedContrast ? 0.55 : (isDark ? 0.34 : 0.24)),
                lineWidth: 1
            )
            .allowsHitTesting(false)
        )
        .onDisappear {
            copyResetTask?.cancel()
            copyResetTask = nil
        }
    }

    private func toggleDetails() {
        withAnimation(HimalayaMotion.standard(reduceMotion: reduceMotion)) {
            detailsPhase = detailsPhase == .expanded ? .collapsed : .expanded
        }
    }

    private func performCopy() {
        if let onCopy {
            onCopy()
        } else {
            let payload = Self.resolveContent(summary: summary, details: details).copyPayload
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(payload, forType: .string)
        }
        copyPhase = .confirmed
        copyResetTask?.cancel()
        copyResetTask = Task { @MainActor in
            do {
                try await Task.sleep(for: .milliseconds(1200))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            copyPhase = .idle
        }
    }
}

// MARK: - 3. Full Disk Access (FDA) Guided Permission Card

private struct IndexedPermissionStep: Identifiable, Sendable, Equatable {
    let id: Int
    let text: String
}

private struct PermissionStepRowView: View {
    let step: IndexedPermissionStep
    let isDark: Bool

    nonisolated init(step: IndexedPermissionStep, isDark: Bool) {
        self.step = step
        self.isDark = isDark
    }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Text(verbatim: "\(step.id + 1)")
                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(HimalayaColor.textSecondary(isDark))
                .frame(width: 18, height: 18)
                .background(HimalayaColor.segmentedTrack(isDark), in: Circle())

            Text(step.text)
                .font(.system(size: 12))
                .foregroundStyle(HimalayaColor.textSecondary(isDark))
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

public struct HimalayaPermissionGuideView: View {
    public static let fullDiskAccessSettingsURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles"
    )!

    public enum ActionRowLayout: Equatable, Sendable {
        case inline
        case stacked

        public static let stackedBreakpoint: CGFloat = 460
        public static let hysteresis: CGFloat = 14

        public nonisolated static func classify(
            width: CGFloat,
            current: ActionRowLayout? = nil
        ) -> ActionRowLayout {
            guard width > 0 else { return current ?? .inline }
            guard let current else {
                return width < stackedBreakpoint ? .stacked : .inline
            }
            let half = hysteresis / 2.0
            switch current {
            case .inline:
                return width < (stackedBreakpoint - half) ? .stacked : .inline
            case .stacked:
                return width >= (stackedBreakpoint + half) ? .inline : .stacked
            }
        }
    }

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    public let title: String
    public let subtitle: String?
    public let steps: [String]
    public let openSettingsTitle: String
    public let revealAppTitle: String
    public let recheckTitle: String?
    public let isRechecking: Bool
    public let onOpenSettings: (() -> Void)?
    public let onRevealApp: (() -> Void)?
    public let onRecheck: (() -> Void)?

    @State private var actionRowLayout: ActionRowLayout = .inline
    @State private var hasMeasuredWidth = false

    public init(
        title: String,
        subtitle: String? = nil,
        steps: [String],
        openSettingsTitle: String,
        revealAppTitle: String,
        recheckTitle: String? = nil,
        isRechecking: Bool = false,
        onOpenSettings: (() -> Void)? = nil,
        onRevealApp: (() -> Void)? = nil,
        onRecheck: (() -> Void)? = nil
    ) {
        self.title = title
        self.subtitle = subtitle
        self.steps = steps
        self.openSettingsTitle = openSettingsTitle
        self.revealAppTitle = revealAppTitle
        self.recheckTitle = recheckTitle
        self.isRechecking = isRechecking
        self.onOpenSettings = onOpenSettings
        self.onRevealApp = onRevealApp
        self.onRecheck = onRecheck
    }

    public var body: some View {
        let isDark = colorScheme == .dark
        let increasedContrast = colorSchemeContrast == .increased
        let amber = HimalayaColor.statusAmber(isDark)
        let cardShape = RoundedRectangle(cornerRadius: HimalayaRadius.control + 3, style: .continuous)
        let indexedSteps = steps.enumerated().map { IndexedPermissionStep(id: $0.offset, text: $0.element) }

        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: HimalayaRadius.cardInner, style: .continuous)
                        .fill(amber.opacity(isDark ? 0.18 : 0.12))
                    HimalayaIcon("lock.shield", size: 14)
                        .foregroundStyle(amber)
                }
                .frame(width: 30, height: 30)
                .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(HimalayaColor.textPrimary(isDark))
                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.system(size: 12))
                            .foregroundStyle(HimalayaColor.textSecondary(isDark))
                            .lineSpacing(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            if !indexedSteps.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(indexedSteps) { @Sendable step in
                        PermissionStepRowView(step: step, isDark: isDark)
                    }
                }
                .padding(.leading, 2)
            }

            if actionRowLayout == .stacked {
                VStack(alignment: .leading, spacing: 8) {
                    HimalayaPrimaryButton(
                        openSettingsTitle,
                        systemImage: "gearshape",
                        fullWidth: true,
                        action: handleOpenSettings
                    )

                    HStack(spacing: 8) {
                        HimalayaSecondaryButton(
                            revealAppTitle,
                            systemImage: "folder",
                            fullWidth: recheckTitle == nil || onRecheck == nil,
                            action: handleRevealApp
                        )

                        if let recheckTitle, let onRecheck {
                            Spacer(minLength: 4)
                            HimalayaSecondaryButton(
                                recheckTitle,
                                systemImage: "arrow.clockwise",
                                isLoading: isRechecking,
                                action: onRecheck
                            )
                        }
                    }
                }
            } else {
                HStack(spacing: 8) {
                    HimalayaPrimaryButton(
                        openSettingsTitle,
                        systemImage: "gearshape",
                        action: handleOpenSettings
                    )

                    HimalayaSecondaryButton(
                        revealAppTitle,
                        systemImage: "folder",
                        action: handleRevealApp
                    )

                    if let recheckTitle, let onRecheck {
                        Spacer(minLength: 4)
                        HimalayaSecondaryButton(
                            recheckTitle,
                            systemImage: "arrow.clockwise",
                            isLoading: isRechecking,
                            action: onRecheck
                        )
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { width in
            guard width > 0 else { return }
            let nextLayout: ActionRowLayout
            if hasMeasuredWidth {
                nextLayout = ActionRowLayout.classify(width: width, current: actionRowLayout)
            } else {
                hasMeasuredWidth = true
                nextLayout = ActionRowLayout.classify(width: width)
            }
            if actionRowLayout != nextLayout {
                actionRowLayout = nextLayout
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(amber.opacity(isDark ? 0.10 : 0.055), in: cardShape)
        .overlay(
            cardShape.strokeBorder(
                amber.opacity(increasedContrast ? 0.50 : (isDark ? 0.30 : 0.24)),
                lineWidth: 1
            )
            .allowsHitTesting(false)
        )
    }

    private func handleOpenSettings() {
        if let onOpenSettings {
            onOpenSettings()
        } else {
            NSWorkspace.shared.open(Self.fullDiskAccessSettingsURL)
        }
    }

    private func handleRevealApp() {
        if let onRevealApp {
            onRevealApp()
        } else {
            NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
        }
    }
}

// MARK: - 4. Offline Snapshot Degradation Badge (Amber 24pt)

public struct HimalayaOfflineSnapshotBadge: View {
    public let label: String
    public let helpText: String?

    public nonisolated init(_ label: String, helpText: String? = nil) {
        self.label = label
        self.helpText = helpText
    }

    public var body: some View {
        if let helpText, !helpText.isEmpty {
            HimalayaBadge(label, tone: .amber, leading: .symbol("icloud.slash"))
                .help(helpText)
        } else {
            HimalayaBadge(label, tone: .amber, leading: .symbol("icloud.slash"))
        }
    }
}

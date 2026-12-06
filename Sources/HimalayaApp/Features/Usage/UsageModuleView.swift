import AppKit
import Foundation
import HimalayaCore
import HimalayaDesign
import SwiftUI

// MARK: - Explicit Module Interaction Phases (Zero Loose Booleans)

private enum UsageModuleHoverPhase: Equatable, Sendable {
    case idle
    case hovered
}

private enum UsageModuleFocusPhase: Equatable, Sendable {
    case idle
    case keyboard
}

// MARK: - Main Usage Workspace Module View (Atelier Single-Row 0px-CLS Root + Zero-Loss Push Detail)

public struct UsageModuleView: View {
    @Bindable public var viewModel: UsageViewModel
    public let l10n: L10n
    public let onOpenSettings: (() -> Void)?

    @Environment(\.controlActiveState) private var controlActiveState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(
        viewModel: UsageViewModel,
        l10n: L10n,
        onOpenSettings: (() -> Void)? = nil
    ) {
        self.viewModel = viewModel
        self.l10n = l10n
        self.onOpenSettings = onOpenSettings
    }

    public var body: some View {
        let isDetailPresented = !viewModel.detailRoute.isRoot
        let pushTransition: AnyTransition = reduceMotion
            ? .opacity
            : .move(edge: .trailing).combined(with: .opacity)

        ZStack(alignment: .topLeading) {
            if !isDetailPresented {
                rootWorkspaceScaffold
                    .transition(.opacity)
            } else {
                UsageDetailPushHostView(viewModel: viewModel, l10n: l10n)
                    .transition(pushTransition)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .animation(HimalayaMotion.standard(reduceMotion: reduceMotion), value: isDetailPresented)
        .onKeyPress(phases: .down) { keyPress in
            handleWorkspaceKeyPress(keyPress)
        }
        .onAppear {
            viewModel.setWindowActive(controlActiveState != .inactive)
            viewModel.setVisible(true)
        }
        .onDisappear {
            viewModel.setVisible(false)
        }
        .onChange(of: controlActiveState) { _, newState in
            viewModel.setWindowActive(newState != .inactive)
        }
    }

    private var rootWorkspaceScaffold: some View {
        let isRequestsTab = viewModel.activeTab == .requests

        return HimalayaPageScaffold(
            moduleKey: WorkspaceModuleID.usage.rawValue,
            title: l10n.moduleUsage,
            layoutMode: isRequestsTab ? .fillViewport : .scrolling,
            widthPolicy: .workbench
        ) {
            WorkspaceModuleIconView(moduleID: .usage, size: 20)
        } pinnedSubheader: {
            UsageQuietTimeRangeStrip(viewModel: viewModel, l10n: l10n)
        } content: {
            VStack(alignment: .leading, spacing: HimalayaSpacing.xxl) {
                UsagePermissionGuideContainerView(viewModel: viewModel, l10n: l10n)

                UsageActiveTabBodyContainerView(viewModel: viewModel, l10n: l10n)

                UsageScanErrorCardContainerView(viewModel: viewModel, l10n: l10n)
            }
            .frame(
                maxWidth: .infinity,
                maxHeight: isRequestsTab ? .infinity : nil,
                alignment: .topLeading
            )
        }
        .headerBadge {
            UsageOfflineSnapshotBadgeContainer(viewModel: viewModel, l10n: l10n)
        }
        .headerCenter {
            UsageHeaderTabSwitcher(viewModel: viewModel, l10n: l10n)
        }
        .headerStatus {
            UsageHeaderMethodologyHelpTrigger(l10n: l10n)
        }
        .headerUtilities {
            UsagePricingStatusPopoverTrigger(viewModel: viewModel, l10n: l10n)
        }
        .headerSecondary {
            UsageHeaderSecondaryActionsContainer(viewModel: viewModel, l10n: l10n)
        }
        .headerOverflowMenu(helpText: l10n.moreActions) {
            UsageHeaderOverflowMenuContent(viewModel: viewModel, l10n: l10n)
        }
    }

    // MARK: - Zero-Conflict Keyboard Shortcuts (`Esc`, `1`/`2`/`3`)

    private func handleWorkspaceKeyPress(_ keyPress: KeyPress) -> KeyPress.Result {
        let isEditingText = NSApp?.keyWindow?.firstResponder is NSTextView

        if keyPress.key == .escape {
            if isEditingText && !viewModel.customDateDraft.isOpen {
                return .ignored
            }
            if viewModel.handleEscape() {
                HimalayaHaptics.tap()
                return .handled
            }
            return .ignored
        }

        guard HimalayaKeyboardSafety.canHandleCustomKeyEvent(),
              !isEditingText,
              keyPress.modifiers.isEmpty else {
            return .ignored
        }

        if let digit = Int(keyPress.characters),
           (1...3).contains(digit),
           viewModel.handleTabShortcut(digit) {
            HimalayaHaptics.snap()
            return .handled
        }

        return .ignored
    }
}

// MARK: - Narrowly Scoped Active Tab Host (@Observable-Isolated)

private struct UsageActiveTabBodyContainerView: View {
    @Bindable var viewModel: UsageViewModel
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.controlActiveState) private var controlActiveState

    var body: some View {
        let isDark = colorScheme == .dark

        switch viewModel.activeTab {
        case .overview:
            UsageOverviewWorkspaceContentView(viewModel: viewModel, l10n: l10n)
                .transaction(value: viewModel.activeTab) { transaction in
                    transaction.animation = nil
                    transaction.disablesAnimations = true
                }

        case .sessions:
            UsageSessionsWorkspaceContentView(viewModel: viewModel, l10n: l10n, isDark: isDark)
                .transaction(value: viewModel.activeTab) { transaction in
                    transaction.animation = nil
                    transaction.disablesAnimations = true
                }

        case .requests:
            UsageRequestsTabContentView(
                viewModel: viewModel,
                l10n: l10n,
                isDark: isDark,
                theme: theme,
                isWindowActive: controlActiveState != .inactive
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .transaction(value: viewModel.activeTab) { transaction in
                transaction.animation = nil
                transaction.disablesAnimations = true
            }
        }
    }
}

// MARK: - Overview Tab Atelier Skeleton (Borderless Hero -> Standalone Trend -> 820pt±7pt Explore/Attribution Grid)

private struct UsageOverviewWorkspaceContentView: View {
    @Bindable var viewModel: UsageViewModel
    let l10n: L10n

    var body: some View {
        let hasWindowActivity = viewModel.heroMetrics.totalRequests > 0 || viewModel.focusedBucket != nil

        VStack(alignment: .leading, spacing: HimalayaSpacing.xxl) {
            UsageOverviewHeroSection(viewModel: viewModel, l10n: l10n)

            if hasWindowActivity {
                ConcentricCard {
                    UsageTrendChartView(
                        series: viewModel.trendChartSeries(l10n: l10n),
                        activeMetric: viewModel.activeOverviewMetric,
                        style: viewModel.trendChartStyle,
                        focusedBucketID: viewModel.focusedBucketID,
                        l10n: l10n,
                        onSelectMetric: { metric in
                            viewModel.selectOverviewMetric(metric)
                        },
                        onSelectStyle: { style in
                            viewModel.selectTrendChartStyle(style)
                        },
                        onToggleFocusedBucket: { bucketID in
                            viewModel.toggleFocusedBucket(bucketID)
                        }
                    )
                }

                UsageExploreAttributionGridView(viewModel: viewModel, l10n: l10n)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Sessions Tab Container (Sort Control + Virtualized Session Tree)

private struct UsageSessionsWorkspaceContentView: View {
    let viewModel: UsageViewModel
    let l10n: L10n
    let isDark: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if viewModel.hasConversationMetadata {
                HStack(spacing: 8) {
                    Spacer(minLength: 0)

                    UsageSessionSortMenuButton(
                        activeSortKey: viewModel.sessionSortKey,
                        l10n: l10n,
                        onSelectSort: { key in
                            viewModel.selectSessionSortKey(key)
                        }
                    )
                }
            }

            UsageSessionsTabContentView(
                viewModel: viewModel,
                l10n: l10n,
                isDark: isDark
            )
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct UsageSessionSortMenuButton: View {
    let activeSortKey: UsageSessionSortKey
    let l10n: L10n
    let onSelectSort: @MainActor @Sendable (UsageSessionSortKey) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var hoverPhase: UsageModuleHoverPhase = .idle
    @State private var focusPhase: UsageModuleFocusPhase = .idle
    @FocusState private var isFocused: Bool

    var body: some View {
        let isDark = colorScheme == .dark
        let increasedContrast = colorSchemeContrast == .increased
        let shape = RoundedRectangle(cornerRadius: HimalayaRadius.control, style: .continuous)
        let options = UsageSessionSortKey.allCases
        let currentTitle = l10n.usageSessionSortOption(activeSortKey)
        let currentL10n = l10n
        let selectedKey = activeSortKey
        let selectAction = onSelectSort

        Menu {
            ForEach(options) { @Sendable option in
                UsageSessionSortMenuItem(
                    label: currentL10n.usageSessionSortOption(option),
                    isSelected: option == selectedKey,
                    option: option,
                    onSelect: selectAction
                )
            }
        } label: {
            HStack(spacing: 5) {
                HimalayaIcon("arrow.up.arrow.down", size: 11)
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
                    .accessibilityHidden(true)
                Text(verbatim: currentTitle)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                    .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, 10)
            .frame(height: HimalayaControlHeight.standard)
            .background(
                hoverPhase == .hovered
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
                    HimalayaFocusRing(shape: shape, isVisible: focusPhase == .keyboard)
                }
            )
            .frame(minHeight: HimalayaHitTarget.minimum)
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(HimalayaPressButtonStyle())
        .focusEffectDisabled()
        .focused($isFocused)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: hoverPhase)
        .help(l10n.usageSessionSortMenuLabel)
        .accessibilityLabel("\(l10n.usageSessionSortMenuLabel): \(currentTitle)")
        .onHover { hovering in
            hoverPhase = hovering ? .hovered : .idle
        }
        .onChange(of: isFocused) { _, focused in
            focusPhase = (focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()) ? .keyboard : .idle
        }
    }
}

private struct UsageSessionSortMenuItem: View {
    let label: String
    let isSelected: Bool
    let option: UsageSessionSortKey
    let onSelect: @MainActor @Sendable (UsageSessionSortKey) -> Void

    nonisolated init(
        label: String,
        isSelected: Bool,
        option: UsageSessionSortKey,
        onSelect: @escaping @MainActor @Sendable (UsageSessionSortKey) -> Void
    ) {
        self.label = label
        self.isSelected = isSelected
        self.option = option
        self.onSelect = onSelect
    }

    var body: some View {
        Button {
            HimalayaHaptics.snap()
            onSelect(option)
        } label: {
            if isSelected {
                Label(label, systemImage: "checkmark")
            } else {
                Text(verbatim: label)
            }
        }
    }
}

// MARK: - Full-Width Zero-Loss Detail Push Host (Session 5-Card + Request 5-Card)

private struct UsageDetailPushHostView: View {
    let viewModel: UsageViewModel
    let l10n: L10n

    var body: some View {
        switch viewModel.detailRoute {
        case .root:
            EmptyView()

        case .sessionDetail(_, let returnTab, _, _, let expandedStepID):
            if let detailSnapshot = viewModel.sessionDetailViewSnapshot(l10n: l10n) {
                UsageSessionDetailPageView(
                    viewModel: viewModel,
                    snapshot: detailSnapshot,
                    returnTab: returnTab,
                    expandedStepID: expandedStepID,
                    l10n: l10n,
                    onPop: {
                        viewModel.popDetail()
                    },
                    onSelectActor: { actorID in
                        viewModel.selectDetailActorFilter(actorID)
                    },
                    onSelectTopStepSort: { sort in
                        viewModel.selectDetailTopStepSort(sort)
                    },
                    onToggleExpandStep: { stepID in
                        viewModel.toggleDetailExpandedStep(stepID)
                    },
                    onCopySessionID: { id in
                        viewModel.copySessionID(id, l10n: l10n)
                    },
                    onCopySummary: {
                        if let session = viewModel.inspectedSession {
                            viewModel.copySessionSummary(session, l10n: l10n)
                        }
                    },
                    onCopyStepSummary: { step in
                        viewModel.copySessionStepSummary(step, l10n: l10n)
                    }
                )
            } else {
                EmptyView()
            }

        case .requestDetail(_, let returnTab):
            if let record = viewModel.inspectedRequest {
                UsageRequestDetailPageView(
                    viewModel: viewModel,
                    record: record,
                    returnTab: returnTab,
                    l10n: l10n,
                    onCopyField: { value, toast in
                        viewModel.copyRequestField(value, toastMessage: toast)
                    },
                    onCopyJSON: { rec in
                        viewModel.copyRequestJSON(rec, l10n: l10n)
                    },
                    onPop: {
                        viewModel.popDetail()
                    }
                )
            } else {
                EmptyView()
            }
        }
    }
}

// MARK: - Narrowly Scoped Header Slot Containers & Graceful Degradation Views

private struct UsageOfflineSnapshotBadgeContainer: View {
    let viewModel: UsageViewModel
    let l10n: L10n

    var body: some View {
        if viewModel.isOfflineSnapshotDegraded {
            HimalayaOfflineSnapshotBadge(
                viewModel.offlineSnapshotBadgeText(l10n: l10n),
                helpText: l10n.usageOfflineSnapshotHelp
            )
        }
    }
}

private struct UsageHeaderSecondaryActionsContainer: View {
    let viewModel: UsageViewModel
    let l10n: L10n

    var body: some View {
        HStack(spacing: 6) {
            UsageHeaderScanActionButton(viewModel: viewModel, l10n: l10n)
            UsageHeaderExportMenuButton(viewModel: viewModel, l10n: l10n)
        }
    }
}

private struct UsageHeaderOverflowMenuContent: View {
    let viewModel: UsageViewModel
    let l10n: L10n

    var body: some View {
        if viewModel.isScanning {
            Button(l10n.usageCancelScan) {
                viewModel.cancelActiveScan()
            }
        } else {
            Button(l10n.usageScanAction) {
                viewModel.manualRescan()
            }
        }

        if viewModel.isRefreshingPrices {
            Button(l10n.usageCancelPricingRefresh) {
                viewModel.cancelActivePricingRefresh()
            }
        } else {
            Button(l10n.usageRefreshPricing) {
                viewModel.manualRefreshPrices()
            }
        }

        Divider()

        UsageHeaderExportMenuItems(viewModel: viewModel, l10n: l10n)
    }
}

private struct UsagePermissionGuideContainerView: View {
    let viewModel: UsageViewModel
    let l10n: L10n

    var body: some View {
        if viewModel.isPermissionDenied {
            HimalayaPermissionGuideView(
                title: l10n.usageFdaTitle,
                subtitle: l10n.usageFdaSubtitle,
                steps: [
                    l10n.usageFdaStep1,
                    l10n.usageFdaStep2,
                    l10n.usageFdaStep3
                ],
                openSettingsTitle: l10n.usageFdaOpenSettings,
                revealAppTitle: l10n.usageFdaRevealApp,
                recheckTitle: l10n.usageFdaRecheck,
                isRechecking: viewModel.isScanning,
                onRecheck: {
                    viewModel.manualRescan()
                }
            )
        }
    }
}

private struct UsageScanErrorCardContainerView: View {
    let viewModel: UsageViewModel
    let l10n: L10n

    var body: some View {
        if let kind = viewModel.telemetryMachine.errorKind, kind != .permissionDenied {
            HimalayaErrorCardView(
                title: l10n.usageScanErrorTitle(kind),
                summary: viewModel.lastScanErrorMessage ?? l10n.usageScanErrorTitle(kind),
                details: nil,
                showDetailsLabel: l10n.showDetails,
                hideDetailsLabel: l10n.hideDetails,
                copyHelpText: l10n.copyError,
                retryTitle: l10n.retry,
                isRetrying: viewModel.isScanning,
                onRetry: {
                    viewModel.manualRescan()
                }
            )
        }
    }
}

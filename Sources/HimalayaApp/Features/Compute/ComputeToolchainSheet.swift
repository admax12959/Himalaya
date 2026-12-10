import AppKit
import HimalayaCore
import HimalayaDesign
import HimalayaInfra
import SwiftUI

// MARK: - Colab Toolchain Manager (single fixed 520×460 canvas driven by `ColabToolchainSetupMachine`)

/// One sheet for every toolchain page (install · running · ready · needs action · confirm uninstall · completed · failed).
/// Pages cross-fade in 0.16s inside a fixed chrome; the 44pt headline block keeps the title row from jumping.
struct ComputeToolchainSheet: View {
    @Bindable var viewModel: ComputeViewModel
    let l10n: L10n
    let onOpenProxySettings: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.himalayaTheme) private var theme
    @State private var isMoreExpanded = false
    @State private var isManualInstallExpanded = false
    @State private var isUnlinkConfirmationPresented = false

    private enum Page: Hashable { case loading, install, running, ready, needsAction, confirmUninstall, completed, failed }

    private static let uvCleanupCommand = #"uv cache clean && rm -rf "$(uv python dir)" "$(uv tool dir)" && rm -f "$HOME/.local/bin/uv" "$HOME/.local/bin/uvx""#

    var body: some View {
        let isDark = colorScheme == .dark
        let canvas = viewModel.toolchainMachine.canvas
        let page = resolvedPage(canvas)
        let isReady: Bool = if case .ready = canvas { true } else { false }
        let showsRoute = viewModel.toolchainCanvasShowsRoute || (isReady && isMoreExpanded)

        HimalayaSheetChrome(
            title: l10n.toolchainSheetTitle, systemImage: "shippingbox", iconTone: .accent, size: .standard,
            cancelTitle: cancelTitle(for: canvas), closeHelpText: l10n.close,
            showsStatusStrip: showsRoute, showsCancelButton: showsCancelButton(for: canvas),
            onClose: { viewModel.dismissActiveSheet() },
            subheader: { EmptyView() },
            statusStrip: { routeStrip(isDark: isDark) },
            leadingFooter: { leadingFooter(canvas) },
            primaryFooter: { primaryFooter(canvas) }
        ) {
            ZStack(alignment: .topLeading) {
                pageBody(canvas, page: page, isDark: isDark)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    .id(page)
                    .transition(.opacity)
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: HimalayaMotion.fastDuration), value: page)
        }
        .onChange(of: isMoreExpanded) { _, expanded in if expanded { viewModel.refreshToolchainRoute() } }
        .onChange(of: viewModel.proxyHub.workflowState.isIdle) { _, idle in
            if idle && showsRoute { viewModel.refreshToolchainRoute() }
        }
        .onChange(of: viewModel.proxyHub.hasExplicitConfig) { _, explicit in
            if explicit && showsRoute && viewModel.proxyHub.workflowState.isIdle { viewModel.refreshToolchainRoute() }
        }
        .onChange(of: viewModel.proxyHub.config) { _, _ in
            if showsRoute && viewModel.proxyHub.workflowState.isIdle { viewModel.refreshToolchainRoute() }
        }
        .confirmationDialog(l10n.toolchainUnlinkConfirmTitle, isPresented: $isUnlinkConfirmationPresented) {
            Button(l10n.toolchainUnlinkConfirmAction) { viewModel.clearCustomColabPath() }
            Button(l10n.cancel, role: .cancel) {}
        } message: {
            Text(l10n.toolchainUnlinkConfirmMessage)
        }
    }

    private func resolvedPage(_ canvas: ColabToolchainSetupMachine.CanvasMode) -> Page {
        switch canvas {
        case .install: viewModel.toolchainReport == nil ? .loading : .install
        case .running: .running
        case .ready: .ready
        case .needsAction: .needsAction
        case .confirmUninstall: .confirmUninstall
        case .completed: .completed
        case .failed: .failed
        }
    }

    // MARK: - Pages

    @ViewBuilder
    private func pageBody(_ canvas: ColabToolchainSetupMachine.CanvasMode, page: Page, isDark: Bool) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            switch canvas {
            case .install(let isReinstall, let uvPresent):
                if page == .loading { loadingBody(isDark: isDark) } else { installBody(isReinstall: isReinstall, uvPresent: uvPresent, isDark: isDark) }
            case .running(_, let op, let steps, _, _, _, _, _):
                runningBody(op: op, steps: steps, isDark: isDark)
            case .ready(let compat, let source, let version, let path, let checkedAt, let keychain):
                readyBody(compat: compat, source: source, version: version, path: path, checkedAt: checkedAt, keychainACLNeeded: keychain, isDark: isDark)
            case .needsAction(let compat, _, _, let path):
                needsActionBody(compat: compat, path: path, isDark: isDark)
            case .confirmUninstall(let purge, let emails, let purging, let purgeError, let purged):
                confirmUninstallBody(purge: purge, emails: emails, isPurging: purging, purgeError: purgeError, accountsPurged: purged, isDark: isDark)
            case .completed(let op, let recovered, let hasAccount, let keychain, let uvHint, _):
                completedBody(op: op, recoveredEmail: recovered, hasActiveAccount: hasAccount, keychainACLNeeded: keychain, showUVHint: uvHint, isDark: isDark)
            case .failed(let op, let code, let logPath):
                failedBody(op: op, code: code, logPath: logPath, isDark: isDark)
            }
        }
    }

    private func loadingBody(isDark: Bool) -> some View {
        HStack(spacing: 8) {
            DelayedLoadingSpinner(isLoading: true, tint: theme.accent)
            Text(l10n.toolchainCheckingStatus).font(.system(size: 13)).foregroundStyle(HimalayaColor.textSecondary(isDark))
        }
        .frame(height: 44, alignment: .leading)
    }

    @ViewBuilder
    private func installBody(isReinstall: Bool, uvPresent: Bool, isDark: Bool) -> some View {
        headline(isReinstall ? l10n.toolchainReinstallTitle : l10n.toolchainInstallTitle, subtitle: l10n.toolchainInstallSubtitle, symbol: "arrow.down.circle", tint: theme.accent, isDark: isDark)
        if isReinstall || uvPresent {
            noteRow(l10n.toolchainFastReinstallNote, symbol: "bolt.fill", tint: theme.accent, isDark: isDark)
        }
        if isReinstall, viewModel.toolchainMachine.lastUninstallPurgedAccounts == false {
            noteRow(l10n.toolchainReinstallKeepsSignInNote, symbol: "person.crop.circle.badge.checkmark", tint: HimalayaColor.statusGreen(isDark), isDark: isDark)
        }
        ToolchainStepList(labels: l10n.toolchainStepLabels(for: .install), steps: Array(repeating: .pending, count: 3), isDark: isDark, accent: theme.accent)
        bodyText(l10n.toolchainInstallReassurance, isDark: isDark)
        blockHint(isDark: isDark)
        DisclosureGroup(isExpanded: $isManualInstallExpanded) {
            manualInstallContent(isDark: isDark).padding(.top, 8)
        } label: {
            Text(l10n.toolchainManualInstallTitle).font(.system(size: 12.5, weight: .medium)).foregroundStyle(HimalayaColor.textSecondary(isDark))
        }
    }

    @ViewBuilder
    private func manualInstallContent(isDark: Bool) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            bodyText(l10n.toolchainManualInstallHint, isDark: isDark, size: 12)
            if let command = viewModel.toolchainManualInstallCommand {
                HStack(spacing: 8) {
                    Text(command)
                        .font(.system(size: 11.5, design: .monospaced)).foregroundStyle(HimalayaColor.textPrimary(isDark))
                        .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                        .padding(.horizontal, 8).frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
                        .background(HimalayaColor.segmentedTrack(isDark), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    HimalayaIconButton(systemImage: "doc.on.doc", helpText: l10n.toolchainCopyCommand) { copyToPasteboard(command) }
                }
            }
            HimalayaSecondaryButton(l10n.toolchainChooseExistingColab, systemImage: "folder") { presentColabFilePicker() }
            customPathError(isDark: isDark)
        }
    }

    @ViewBuilder
    private func runningBody(op: ColabToolchainOperationKind, steps: [ColabToolchainStepStatus], isDark: Bool) -> some View {
        headline(l10n.toolchainRunningTitle(op), subtitle: l10n.toolchainRunningSubtitle, symbol: "terminal", tint: theme.accent, isDark: isDark)
        ToolchainStepList(labels: l10n.toolchainStepLabels(for: op), steps: steps, isDark: isDark, accent: theme.accent)
        bodyText(l10n.toolchainRunningHint, isDark: isDark, size: 12, tertiary: true)
    }

    @ViewBuilder
    private func readyBody(compat: ColabToolchainCompatibility, source: ColabToolchainInstallSource, version: String, path: String, checkedAt: Date, keychainACLNeeded: Bool, isDark: Bool) -> some View {
        headline(l10n.toolchainReadyTitle, subtitle: nil, symbol: "checkmark.seal.fill", tint: HimalayaColor.statusGreen(isDark), isDark: isDark)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(l10n.toolchainVersionLine(version)).font(.system(size: 13)).monospacedDigit().foregroundStyle(HimalayaColor.textPrimary(isDark))
                if case .compatibleUnverified = compat {
                    Text(l10n.toolchainUnverifiedNote).font(.system(size: 12)).foregroundStyle(HimalayaColor.statusAmber(isDark)).lineLimit(1)
                }
            }
            HStack(spacing: 6) {
                Text(path).font(.system(size: 12, design: .monospaced)).foregroundStyle(HimalayaColor.textSecondary(isDark))
                    .lineLimit(1).truncationMode(.middle).textSelection(.enabled).help(path)
                Text(l10n.toolchainSourceNote(viewModel.customColabPath != nil ? .customPath : source))
                    .font(.system(size: 12)).foregroundStyle(HimalayaColor.textTertiary(isDark)).lineLimit(1).fixedSize()
            }
            HStack(spacing: 6) {
                Text(l10n.toolchainLastChecked(ComputeViewModel.formatClockHHMM(checkedAt)))
                    .font(.system(size: 12)).monospacedDigit().foregroundStyle(HimalayaColor.textTertiary(isDark))
                HimalayaIconButton(systemImage: "arrow.clockwise", helpText: l10n.toolchainRecheckAction, isLoading: viewModel.isToolchainRechecking) {
                    viewModel.recheckToolchain()
                }
            }
        }
        if keychainACLNeeded {
            keychainRow(l10n.toolchainKeychainNeeded, isDark: isDark) { viewModel.recheckToolchain() }
        }
        blockHint(isDark: isDark)
        DisclosureGroup(isExpanded: $isMoreExpanded) {
            VStack(alignment: .leading, spacing: 8) {
                if source == .uvManaged || source == .pipx {
                    HimalayaSecondaryButton(l10n.toolchainRepairReinstallAction, systemImage: "wrench.and.screwdriver", isLoading: viewModel.isToolchainLaunching, isDisabled: !viewModel.toolchainRoute.canLaunchNetworkMutation || viewModel.isToolchainLaunching) {
                        viewModel.startToolchainOperation(.repair)
                    }
                }
                HimalayaSecondaryButton(l10n.toolchainChooseOtherColab, systemImage: "folder") { presentColabFilePicker() }
                if viewModel.customColabPath != nil {
                    HimalayaSecondaryButton(l10n.toolchainRestoreAutoDiscovery, systemImage: "arrow.uturn.backward") { viewModel.clearCustomColabPath() }
                }
                customPathError(isDark: isDark)
            }
            .padding(.top, 8)
        } label: {
            Text(l10n.toolchainMoreTitle).font(.system(size: 12.5, weight: .medium)).foregroundStyle(HimalayaColor.textSecondary(isDark))
        }
    }

    @ViewBuilder
    private func needsActionBody(compat: ColabToolchainCompatibility, path: String?, isDark: Bool) -> some View {
        let amber = HimalayaColor.statusAmber(isDark)
        switch compat {
        case .updateAvailable(let installed, let recommended):
            headline(l10n.toolchainUpdateAvailableTitle, subtitle: "\(installed) → \(recommended)", symbol: "arrow.up.circle", tint: theme.accent, isDark: isDark)
            bodyText(l10n.toolchainUpdateKeepsSignIn, isDark: isDark)
        case .incompatible(let version, _):
            headline(l10n.toolchainIncompatibleTitle, subtitle: version.map(l10n.toolchainVersionLine), symbol: "exclamationmark.triangle.fill", tint: amber, isDark: isDark)
            bodyText(l10n.toolchainIncompatibleBody, isDark: isDark)
        case .missingPySocks:
            headline(l10n.toolchainMissingProxySupportTitle, subtitle: nil, symbol: "exclamationmark.triangle.fill", tint: amber, isDark: isDark)
            bodyText(l10n.toolchainMissingProxySupportBody, isDark: isDark)
        case .brokenPython, .notInstalled, .compatible, .compatibleUnverified:
            headline(l10n.toolchainBrokenTitle, subtitle: nil, symbol: "exclamationmark.triangle.fill", tint: amber, isDark: isDark)
            bodyText(l10n.toolchainBrokenBody, isDark: isDark)
        }
        if let path {
            Text(path).font(.system(size: 12, design: .monospaced)).foregroundStyle(HimalayaColor.textTertiary(isDark))
                .lineLimit(1).truncationMode(.middle).help(path)
        }
        blockHint(isDark: isDark)
    }

    @ViewBuilder
    private func confirmUninstallBody(purge: Bool, emails: [String], isPurging: Bool, purgeError: ColabToolchainFailureCode?, accountsPurged: Bool, isDark: Bool) -> some View {
        headline(l10n.toolchainUninstallTitle, subtitle: l10n.toolchainUninstallSubtitle, symbol: "trash", tint: HimalayaColor.textSecondary(isDark), isDark: isDark)
        HStack(alignment: .top, spacing: 8) {
            HimalayaIcon("checkmark.circle.fill", size: 13).foregroundStyle(theme.accent).padding(.top, 2).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(l10n.toolchainUninstallL1Title).font(.system(size: 13, weight: .medium)).foregroundStyle(HimalayaColor.textPrimary(isDark))
                Text(l10n.toolchainUninstallL1Caption).font(.system(size: 12)).foregroundStyle(HimalayaColor.textSecondary(isDark))
            }
        }
        .accessibilityElement(children: .combine)
        let canTogglePurge = !isPurging && !accountsPurged
        Button {
            guard canTogglePurge else { return }
            HimalayaHaptics.tap()
            viewModel.setToolchainPurgeAccounts(!purge)
        } label: {
            HStack(alignment: .top, spacing: 7) {
                HimalayaIcon(purge ? "checkmark.square.fill" : "square", size: 14)
                    .foregroundStyle(purge ? theme.accent : HimalayaColor.textSecondary(isDark))
                    .padding(.top, 2)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(l10n.toolchainUninstallL2Title).font(.system(size: 13, weight: .medium)).foregroundStyle(HimalayaColor.textPrimary(isDark))
                    Text(emailSummary(emails)).font(.system(size: 12)).foregroundStyle(HimalayaColor.textTertiary(isDark)).lineLimit(2)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle(isActive: canTogglePurge))
        .disabled(!canTogglePurge)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(purge ? .isSelected : [])
        if isPurging {
            HStack(spacing: 8) {
                DelayedLoadingSpinner(isLoading: true, tint: theme.accent)
                Text(l10n.toolchainPurgingAccounts).font(.system(size: 12.5)).foregroundStyle(HimalayaColor.textSecondary(isDark))
            }
        } else if let purgeError {
            noteRow(l10n.toolchainPurgeErrorText(purgeError), symbol: "exclamationmark.circle", tint: HimalayaColor.statusAmber(isDark), isDark: isDark)
        } else if accountsPurged {
            noteRow(l10n.toolchainAccountsAlreadyPurged, symbol: "checkmark.circle", tint: HimalayaColor.statusGreen(isDark), isDark: isDark)
        }
        blockHint(isDark: isDark)
    }

    @ViewBuilder
    private func completedBody(op: ColabToolchainOperationKind, recoveredEmail: String?, hasActiveAccount: Bool, keychainACLNeeded: Bool, showUVHint: Bool, isDark: Bool) -> some View {
        headline(l10n.toolchainCompletedTitle(op), subtitle: nil, symbol: "checkmark.circle.fill", tint: HimalayaColor.statusGreen(isDark), isDark: isDark)
        ToolchainCompletedSteps(labels: l10n.toolchainStepLabels(for: op), isDark: isDark, accent: theme.accent)
        if !op.isUninstall {
            if keychainACLNeeded {
                keychainRow(l10n.toolchainCompletedKeychainNeeded, isDark: isDark) { viewModel.recheckToolchain(returnToOverview: true) }
            }
            if op == .reinstallAfterUninstall, let recoveredEmail {
                noteRow(l10n.toolchainRecoveredSignIn(recoveredEmail), symbol: "person.crop.circle.badge.checkmark", tint: HimalayaColor.statusGreen(isDark), isDark: isDark)
            } else if !hasActiveAccount {
                bodyText(l10n.toolchainNextSignInHint, isDark: isDark)
            }
        } else if showUVHint {
            HStack(alignment: .top, spacing: 6) {
                Text(l10n.toolchainUVCleanupHint).font(.system(size: 11.5)).foregroundStyle(HimalayaColor.textTertiary(isDark))
                    .fixedSize(horizontal: false, vertical: true)
                HimalayaIconButton(systemImage: "doc.on.doc", helpText: l10n.toolchainCopyCleanupCommand) { copyToPasteboard(Self.uvCleanupCommand) }
            }
        }
    }

    @ViewBuilder
    private func failedBody(op: ColabToolchainOperationKind, code: ColabToolchainFailureCode, logPath: String?, isDark: Bool) -> some View {
        if code == .cancelled {
            headline(l10n.toolchainStoppedWaitingTitle, subtitle: nil, symbol: "pause.circle", tint: HimalayaColor.textSecondary(isDark), isDark: isDark)
            bodyText(l10n.toolchainStoppedWaitingBody, isDark: isDark)
        } else {
            headline(l10n.toolchainFailedTitle(op), subtitle: nil, symbol: "exclamationmark.triangle.fill", tint: HimalayaColor.statusAmber(isDark), isDark: isDark)
            HimalayaErrorCardView(
                summary: l10n.toolchainFailureMessage(code), details: logPath.map(l10n.toolchainLogPathDetail),
                showDetailsLabel: l10n.showDetails, hideDetailsLabel: l10n.hideDetails, copyHelpText: l10n.copyError
            )
        }
        if let logPath, FileManager.default.fileExists(atPath: logPath) {
            HimalayaSecondaryButton(l10n.toolchainOpenLog, systemImage: "doc.text") { NSWorkspace.shared.open(URL(fileURLWithPath: logPath)) }
        }
        blockHint(isDark: isDark)
    }

    // MARK: - Footer

    private func showsCancelButton(for canvas: ColabToolchainSetupMachine.CanvasMode) -> Bool {
        switch canvas {
        case .confirmUninstall, .completed, .failed: false
        case .install, .running, .ready, .needsAction: true
        }
    }

    private func cancelTitle(for canvas: ColabToolchainSetupMachine.CanvasMode) -> String {
        switch canvas {
        case .running: l10n.toolchainContinueInBackground
        case .install: l10n.cancel
        default: l10n.close
        }
    }

    @ViewBuilder
    private func leadingFooter(_ canvas: ColabToolchainSetupMachine.CanvasMode) -> some View {
        switch canvas {
        case .ready(_, let source, _, let path, _, _):
            sourceLeadingAction(source: source, path: path)
        case .needsAction(_, let source, _, let path):
            sourceLeadingAction(source: source, path: path)
        case .confirmUninstall(let purge, _, let purging, _, _):
            // Destructive confirmation lives on the leading edge and is never bound to Return.
            HimalayaDestructiveButton(purge ? l10n.toolchainUninstallAndSignOutAction : l10n.toolchainUninstallAction, systemImage: "trash", prominence: .solid,
                                      isLoading: purging || viewModel.isToolchainLaunching, isDisabled: purging || viewModel.isToolchainLaunching) {
                viewModel.confirmToolchainUninstall()
            }
        case .completed(let op, _, _, _, _, _) where op.isUninstall:
            HimalayaSecondaryButton(l10n.toolchainReinstallEllipsis) { viewModel.returnToolchainToOverview() }
        case .failed(let op, _, _) where op.requiresNetwork:
            HimalayaSecondaryButton(l10n.toolchainChangeProxyAction) { openProxySettings() }
        default:
            EmptyView()
        }
    }

    @ViewBuilder
    private func sourceLeadingAction(source: ColabToolchainInstallSource, path: String?) -> some View {
        if viewModel.customColabPath != nil || source == .customPath {
            HimalayaSecondaryButton(l10n.toolchainUnlinkEllipsis) { isUnlinkConfirmationPresented = true }
        } else if source == .uvManaged || source == .pipx {
            HimalayaDestructiveButton(l10n.toolchainUninstallEllipsis, prominence: .subtle, isDisabled: viewModel.isToolchainLaunching) {
                viewModel.requestToolchainUninstall()
            }
        } else if let path {
            HimalayaSecondaryButton(l10n.toolchainRevealInFinderEllipsis) {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path).resolvingSymlinksInPath()])
            }
        }
    }

    @ViewBuilder
    private func primaryFooter(_ canvas: ColabToolchainSetupMachine.CanvasMode) -> some View {
        let canLaunch = viewModel.toolchainRoute.canLaunchNetworkMutation
        let launching = viewModel.isToolchainLaunching
        switch canvas {
        case .install(let isReinstall, _):
            if viewModel.toolchainReport != nil {
                HimalayaPrimaryButton(l10n.toolchainInstallInTerminalAction, systemImage: "terminal", isLoading: launching, isDisabled: !canLaunch || launching) {
                    viewModel.startToolchainOperation(isReinstall ? .reinstallAfterUninstall : .install)
                }
                .keyboardShortcut(.defaultAction)
            }
        case .running:
            HimalayaSecondaryButton(l10n.toolchainStopWaitingAction) { viewModel.cancelToolchainWait() }
        case .ready:
            EmptyView()
        case .needsAction(let compat, _, _, _):
            let op = compat.recommendedOperation ?? .repair
            HimalayaPrimaryButton(l10n.toolchainActionTitle(op), isLoading: launching, isDisabled: !canLaunch || launching) {
                viewModel.startToolchainOperation(op)
            }
            .keyboardShortcut(.defaultAction)
        case .confirmUninstall(_, _, let purging, _, _):
            if purging {
                HimalayaSecondaryButton(l10n.cancel) { viewModel.cancelToolchainWait() }
            } else {
                HimalayaSecondaryButton(l10n.toolchainBackAction) { viewModel.returnToolchainToOverview() }
            }
        case .completed(let op, _, let hasAccount, _, _, _):
            if !op.isUninstall && !hasAccount {
                HimalayaPrimaryButton(l10n.toolchainNextSignInAction, systemImage: "person.badge.key") { viewModel.finishToolchainAndBeginSignIn() }
                    .keyboardShortcut(.defaultAction)
            } else {
                HimalayaPrimaryButton(l10n.toolchainDoneAction) { viewModel.dismissActiveSheet() }.keyboardShortcut(.defaultAction)
            }
        case .failed(let op, _, _):
            HimalayaSecondaryButton(l10n.toolchainBackAction) { viewModel.returnToolchainToOverview() }
            HimalayaPrimaryButton(l10n.retryAction, systemImage: "arrow.clockwise", isLoading: launching, isDisabled: (op.requiresNetwork && !canLaunch) || launching) {
                viewModel.startToolchainOperation(op)
            }
            .keyboardShortcut(.defaultAction)
        }
    }

    // MARK: - Network route strip

    @ViewBuilder
    private func routeStrip(isDark: Bool) -> some View {
        let hub = viewModel.proxyHub
        let busy: NetworkRouteStripAction? = switch hub.workflowState.activeJob {
        case .scanningExternal: .autoDetect
        case .readingSystemProxy: .importSystem
        case nil: nil
        }
        let note: String? = if case .externalError(let message) = hub.workflowState.banner { message } else { nil }
        VStack(alignment: .leading, spacing: 0) {
            if case .presenting(let candidates) = hub.candidatePickerState, !candidates.isEmpty {
                HStack(spacing: 10) {
                    Text(l10n.toolchainPickProxyCandidate).font(.system(size: 12.5)).foregroundStyle(HimalayaColor.textSecondary(isDark)).lineLimit(1)
                    Spacer(minLength: 8)
                    let onPickCandidate: @MainActor @Sendable (DetectedProxyCandidate) -> Void = { [viewModel] candidate in
                        viewModel.proxyHub.applyDetectedCandidate(candidate)
                        viewModel.refreshToolchainRoute()
                    }
                    HimalayaMenuButton(l10n.toolchainChooseAction) {
                        ForEach(candidates) { @Sendable candidate in
                            ToolchainCandidateMenuButton(title: "\(candidate.preset.displayName) · \(candidate.host):\(candidate.socksPort)") {
                                onPickCandidate(candidate)
                            }
                        }
                    }
                    .fixedSize()
                }
                .padding(.horizontal, HimalayaSheetChromeMetrics.horizontalPadding).padding(.top, 10)
            }
            NetworkRouteStrip(route: viewModel.toolchainRoute, strings: routeStrings, busyAction: busy, note: note) { action in
                if action == .openSettings { openProxySettings() } else { viewModel.handleToolchainRouteAction(action, l10n: l10n) }
            }
        }
    }

    private var routeStrings: NetworkRouteStripStrings {
        let l = l10n
        return NetworkRouteStripStrings(
            unconfigured: l.toolchainRouteUnconfigured, checking: l.toolchainRouteChecking,
            proxyReady: { l.toolchainRouteProxyReady($0) }, proxyUnreachable: { l.toolchainRouteProxyUnreachable($0) },
            socks5Only: { l.toolchainRouteSocks5Only($0) }, socks5OnlyDetail: l.toolchainRouteSocks5OnlyDetail,
            directReady: l.toolchainRouteDirectReady, directBlocked: l.toolchainRouteDirectBlocked,
            mirrorToggle: l.toolchainRouteMirrorToggle, mirrorDetail: l.toolchainRouteMirrorDetail,
            autoDetect: l.toolchainRouteAutoDetect, importSystem: l.toolchainRouteImportSystem, openSettings: l.toolchainRouteOpenSettings,
            tryDirect: l.toolchainRouteTryDirect, recheck: l.toolchainRouteRecheck, change: l.toolchainRouteChange, more: l.moreActions
        )
    }

    // MARK: - Shared pieces

    /// Locked 44pt headline so page switches never move the content below the chrome header.
    private func headline(_ title: String, subtitle: String?, symbol: String, tint: Color, isDark: Bool) -> some View {
        HStack(spacing: 10) {
            HimalayaIcon(symbol, size: 18).foregroundStyle(tint).frame(width: 22).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 15, weight: .semibold)).foregroundStyle(HimalayaColor.textPrimary(isDark)).lineLimit(1).truncationMode(.tail)
                if let subtitle {
                    Text(subtitle).font(.system(size: 12)).monospacedDigit().foregroundStyle(HimalayaColor.textSecondary(isDark)).lineLimit(1).truncationMode(.tail)
                }
            }
        }
        .frame(height: 44, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    private func bodyText(_ text: String, isDark: Bool, size: CGFloat = 12.5, tertiary: Bool = false) -> some View {
        Text(text).font(.system(size: size))
            .foregroundStyle(tertiary ? HimalayaColor.textTertiary(isDark) : HimalayaColor.textSecondary(isDark))
            .fixedSize(horizontal: false, vertical: true)
    }

    private func noteRow(_ text: String, symbol: String, tint: Color, isDark: Bool) -> some View {
        HStack(alignment: .top, spacing: 8) {
            HimalayaIcon(symbol, size: 12).foregroundStyle(tint).padding(.top, 2).accessibilityHidden(true)
            Text(text).font(.system(size: 12.5)).foregroundStyle(HimalayaColor.textPrimary(isDark)).fixedSize(horizontal: false, vertical: true)
        }
    }

    /// Gentle amber keychain prompt (never a red error card): the fix is a click in the system dialog.
    private func keychainRow(_ text: String, isDark: Bool, onRecheck: @escaping () -> Void) -> some View {
        let amber = HimalayaColor.statusAmber(isDark)
        return ComputeTintedCallout(tint: amber, isDark: isDark, horizontalPadding: 12, verticalPadding: 10) {
            HStack(spacing: 10) {
                HimalayaIcon("key.fill", size: 12).foregroundStyle(amber).accessibilityHidden(true)
                Text(text).font(.system(size: 12.5)).foregroundStyle(HimalayaColor.textPrimary(isDark)).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 6)
                HimalayaSecondaryButton(l10n.toolchainRecheckAction, isLoading: viewModel.isToolchainRechecking, action: onRecheck).fixedSize()
            }
        }
    }

    @ViewBuilder
    private func blockHint(isDark: Bool) -> some View {
        if let reason = viewModel.toolchainMutationBlockReason {
            noteRow(l10n.toolchainBlockReasonText(reason), symbol: "hand.raised", tint: HimalayaColor.statusAmber(isDark), isDark: isDark)
        }
    }

    @ViewBuilder
    private func customPathError(isDark: Bool) -> some View {
        if let error = viewModel.toolchainCustomPathError {
            Text(error).font(.system(size: 12)).foregroundStyle(HimalayaColor.statusAmber(isDark)).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func emailSummary(_ emails: [String]) -> String {
        guard !emails.isEmpty else { return l10n.toolchainNoSignedInAccounts }
        let shown = emails.prefix(3).joined(separator: l10n.computeListSeparator)
        return emails.count > 3 ? l10n.toolchainAccountsAndMore(shown, remaining: emails.count - 3) : shown
    }

    private func openProxySettings() {
        viewModel.dismissActiveSheet()
        onOpenProxySettings()
    }

    private func copyToPasteboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        HimalayaToastCenter.shared.show(l10n.copiedToast, tone: .success)
    }

    private func presentColabFilePicker() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true; panel.canChooseDirectories = false; panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true; panel.treatsFilePackagesAsDirectories = true; panel.resolvesAliases = true
        panel.message = l10n.toolchainChooseColabPanelMessage; panel.prompt = l10n.toolchainChooseColabPanelPrompt
        let localBin = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin", isDirectory: true)
        if FileManager.default.fileExists(atPath: localBin.path) { panel.directoryURL = localBin }
        let vm = viewModel
        panel.begin { response in
            guard response == .OK, let path = panel.url?.path else { return }
            Task { @MainActor in vm.chooseCustomColabPath(path) }
        }
    }
}

// MARK: - Step rows (real progress, LeadingIndicatorSlot-driven)

private struct ToolchainStepList: View {
    private struct StepRow: Identifiable, Sendable {
        let id: Int
        let label: String
        let status: ColabToolchainStepStatus
        let idleContent: LeadingIndicatorIdleContent
        let textColor: Color
    }

    let labels: [String]
    let steps: [ColabToolchainStepStatus]
    let isDark: Bool
    let accent: Color

    var body: some View {
        let isDark = self.isDark
        let accent = self.accent
        let rows = Self.makeRows(labels: labels, steps: steps, isDark: isDark, accent: accent)
        VStack(alignment: .leading, spacing: 8) {
            ForEach(rows) { @Sendable row in
                ToolchainStepRowView(row: row, isDark: isDark, accent: accent)
            }
        }
    }

    private nonisolated static func makeRows(
        labels: [String],
        steps: [ColabToolchainStepStatus],
        isDark: Bool,
        accent: Color
    ) -> [StepRow] {
        var rows: [StepRow] = []
        rows.reserveCapacity(labels.count)
        for (index, label) in labels.enumerated() {
            let status = index < steps.count ? steps[index] : .pending
            rows.append(
                StepRow(
                    id: index,
                    label: label,
                    status: status,
                    idleContent: Self.idleContent(status, isDark: isDark, accent: accent),
                    textColor: Self.textColor(status, isDark: isDark)
                )
            )
        }
        return rows
    }

    private struct ToolchainStepRowView: View {
        let row: StepRow
        let isDark: Bool
        let accent: Color

        nonisolated init(row: StepRow, isDark: Bool, accent: Color) {
            self.row = row; self.isDark = isDark; self.accent = accent
        }

        var body: some View {
            HStack(spacing: 10) {
                LeadingIndicatorSlot(
                    idleContent: row.idleContent, isLoading: row.status == .active, isConfirmed: row.status == .done,
                    checkmarkColor: HimalayaColor.statusGreen(isDark), spinnerTint: accent
                )
                Text(row.label)
                    .font(.system(size: 13, weight: row.status == .active ? .medium : .regular))
                    .foregroundStyle(row.textColor)
                    .lineLimit(1).truncationMode(.tail)
            }
            .frame(minHeight: 22)
            .accessibilityElement(children: .combine)
        }
    }

    private nonisolated static func idleContent(_ status: ColabToolchainStepStatus, isDark: Bool, accent: Color) -> LeadingIndicatorIdleContent {
        switch status {
        case .active: .dot(color: accent, diameter: 7)
        case .failed: .symbol(name: "xmark", size: 10, color: HimalayaColor.statusAmber(isDark))
        case .skipped: .symbol(name: "minus", size: 10, color: HimalayaColor.textTertiary(isDark))
        case .pending, .done: .dot(color: HimalayaColor.textTertiary(isDark).opacity(0.6), diameter: 6)
        }
    }

    private nonisolated static func textColor(_ status: ColabToolchainStepStatus, isDark: Bool) -> Color {
        switch status {
        case .active: HimalayaColor.textPrimary(isDark)
        case .done, .failed: HimalayaColor.textSecondary(isDark)
        case .pending, .skipped: HimalayaColor.textTertiary(isDark)
        }
    }
}

/// Completed page: rows flip to ✓ on a 60ms stagger (all at once with Reduce Motion) with one success haptic.
private struct ToolchainCompletedSteps: View {
    let labels: [String]
    let isDark: Bool
    let accent: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var revealed = 0

    var body: some View {
        ToolchainStepList(labels: labels, steps: Self.makeSteps(count: labels.count, revealed: revealed), isDark: isDark, accent: accent)
            .task {
                HimalayaHaptics.success()
                guard !reduceMotion else { revealed = labels.count; return }
                for index in labels.indices {
                    try? await Task.sleep(for: .milliseconds(60))
                    guard !Task.isCancelled else { return }
                    revealed = index + 1
                }
            }
    }

    private nonisolated static func makeSteps(count: Int, revealed: Int) -> [ColabToolchainStepStatus] {
        var result: [ColabToolchainStepStatus] = []
        result.reserveCapacity(count)
        for index in 0..<count {
            result.append(index < revealed ? .done : .pending)
        }
        return result
    }
}

private struct ToolchainCandidateMenuButton: View {
    let title: String
    let action: @MainActor @Sendable () -> Void

    nonisolated init(title: String, action: @escaping @MainActor @Sendable () -> Void) {
        self.title = title; self.action = action
    }

    var body: some View {
        Button(title, action: action)
    }
}

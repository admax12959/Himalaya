import AppKit
import HimalayaCore
import HimalayaDesign
import HimalayaInfra
import SwiftUI

/// Native AppKit menu bar controller (`NSStatusItem` + lazily mounted `NSPopover`).
/// Single source of truth consuming `ProxyHubViewModel` and `AntigravityViewModel` directly,
/// zero opaque card backing (preserves native translucent `NSPopover` material & seamless top arrow),
/// `[.leftMouseUp]` single-trigger action, non-focus-stealing presentation, and immediate teardown on close.
@MainActor
final class StatusBarController: NSObject, NSPopoverDelegate {
    private let preferencesController: AppPreferencesController
    private let proxyHubViewModel: ProxyHubViewModel
    private let antigravityViewModel: AntigravityViewModel
    private let onOpenMainWindow: () -> Void

    private var statusItem: NSStatusItem?
    private var popover: NSPopover?
    private var outsideClickMonitor: Any?

    private static let cachedTemplateImage: NSImage = {
        let pointSize = NSSize(width: 18, height: 18)
        let resourceNames = ["menubar-18", "menubar-36", "menubar-54"]
        let composite = NSImage(size: pointSize)
        var loadedReps = 0

        for name in resourceNames {
            guard let url = Bundle.main.url(forResource: name, withExtension: "png"),
                  let data = try? Data(contentsOf: url),
                  let rep = NSBitmapImageRep(data: data)
            else {
                continue
            }
            rep.size = pointSize
            composite.addRepresentation(rep)
            loadedReps += 1
        }

        if loadedReps > 0 {
            composite.isTemplate = true
            composite.accessibilityDescription = "Himalaya"
            return composite
        }
        if let fallback = NSImage(systemSymbolName: "mountain.2.fill", accessibilityDescription: "Himalaya") {
            fallback.isTemplate = true
            return fallback
        }
        composite.isTemplate = true
        composite.accessibilityDescription = "Himalaya"
        return composite
    }()

    init(
        preferencesController: AppPreferencesController,
        proxyHubViewModel: ProxyHubViewModel,
        antigravityViewModel: AntigravityViewModel,
        onOpenMainWindow: @escaping () -> Void
    ) {
        self.preferencesController = preferencesController
        self.proxyHubViewModel = proxyHubViewModel
        self.antigravityViewModel = antigravityViewModel
        self.onOpenMainWindow = onOpenMainWindow
        super.init()
    }

    func setVisible(_ visible: Bool) {
        if visible {
            ensureStatusItem()
        } else {
            closePopover()
            if let item = statusItem {
                NSStatusBar.system.removeStatusItem(item)
                statusItem = nil
            }
        }
    }

    func closePopover() {
        removeOutsideClickMonitor()
        if let popover, popover.isShown {
            popover.performClose(nil)
        }
        // Immediately release SwiftUI hosting tree so closed popover incurs zero DisplayLink or Observation cost.
        popover?.contentViewController = nil
    }

    func popoverDidClose(_ notification: Notification) {
        removeOutsideClickMonitor()
        popover?.contentViewController = nil
        if preferencesController.isIOEnabled {
            AppLogCenter.shared.debug(
                category: .app,
                source: "StatusBarController",
                "Menu bar popover closed"
            )
        }
    }

    private func ensureStatusItem() {
        guard statusItem == nil else { return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            button.image = Self.cachedTemplateImage
            button.imagePosition = .imageOnly
            button.toolTip = "Himalaya"
            button.target = self
            button.action = #selector(togglePopover(_:))
            // Single-trigger leftMouseUp prevents left-down / right-up double-flash.
            button.sendAction(on: [.leftMouseUp])
        }
        statusItem = item
    }

    @objc private func togglePopover(_ sender: AnyObject?) {
        if popover?.isShown == true {
            closePopover()
            return
        }
        guard let button = statusItem?.button else { return }
        showPopover(relativeTo: button)
    }

    private func showPopover(relativeTo button: NSStatusBarButton) {
        let activePopover: NSPopover
        if let existing = popover {
            activePopover = existing
        } else {
            let created = NSPopover()
            created.behavior = .transient
            created.animates = true
            created.delegate = self
            popover = created
            activePopover = created
        }

        let rootView = MenuBarPopoverView(
            preferencesController: preferencesController,
            proxyHubViewModel: proxyHubViewModel,
            antigravityViewModel: antigravityViewModel,
            onOpenMainWindow: { [weak self] in
                self?.closePopover()
                self?.onOpenMainWindow()
            }
        )
        let hostingController = NSHostingController(rootView: rootView)
        hostingController.sizingOptions = .preferredContentSize

        switch preferencesController.appearance {
        case .system:
            activePopover.appearance = nil
        case .light:
            activePopover.appearance = NSAppearance(named: .aqua)
        case .dark:
            activePopover.appearance = NSAppearance(named: .darkAqua)
        }

        activePopover.contentViewController = hostingController

        // Never call `makeKey()` so opening the menu bar popover does not steal focus or raise the main window.
        activePopover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        installOutsideClickMonitor()
        if preferencesController.isIOEnabled {
            AppLogCenter.shared.debug(
                category: .app,
                source: "StatusBarController",
                "Menu bar popover opened"
            )
        }
    }

    private func installOutsideClickMonitor() {
        removeOutsideClickMonitor()
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.closePopover()
            }
        }
    }

    private func removeOutsideClickMonitor() {
        if let monitor = outsideClickMonitor {
            NSEvent.removeMonitor(monitor)
            outsideClickMonitor = nil
        }
    }
}

private struct MenuBarPopoverView: View {
    @Bindable var preferencesController: AppPreferencesController
    @Bindable var proxyHubViewModel: ProxyHubViewModel
    @Bindable var antigravityViewModel: AntigravityViewModel
    let onOpenMainWindow: () -> Void

    @Environment(\.colorScheme) private var systemScheme
    @State private var probeRevealPhase: ProbingRevealPhase = .hidden

    var body: some View {
        let effectiveScheme: ColorScheme = switch preferencesController.appearance {
        case .system: systemScheme
        case .light: .light
        case .dark: .dark
        }
        let isDark = effectiveScheme == .dark
        let l10n = preferencesController.l10n
        let diagnosticsSummary = Self.diagnosticsPresentation(for: antigravityViewModel, l10n: l10n)
        let directLaunchSummary = Self.directLaunchPresentation(for: antigravityViewModel, l10n: l10n)
        let activeError = antigravityViewModel.lastLaunchErrorMessage ?? proxyHubViewModel.activeErrorMessage
        let isGateActive = antigravityViewModel.launchGateMachine.isBusy
        let isLaunching = antigravityViewModel.processState.isLaunching
        let isRunning = antigravityViewModel.processState.isRunning
        let activeProbeTaskID = proxyHubViewModel.activeProbeTaskID
        let showProbeCancelLabel = probeRevealPhase.isRevealed(for: activeProbeTaskID)

        VStack(alignment: .leading, spacing: 10) {
            // Header: Brand mark + wordmark (single status truth kept in rows below; no duplicate StatusPill)
            HStack(spacing: 8) {
                HimalayaPeakMark(style: .micro, size: 18)
                HimalayaWordmark(fontSize: 14)
                Spacer(minLength: 8)
            }

            HimalayaRowDivider()

            // Single-source-of-truth single-line status key-value rows
            VStack(alignment: .leading, spacing: 7) {
                let proxyCapsule = proxyHubViewModel.latencyCapsulePresentation(l10n: l10n)
                HStack(spacing: 8) {
                    Text(l10n.menuBarProxyTitle)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                        .lineLimit(1)
                        .layoutPriority(1)

                    Spacer(minLength: 6)

                    HStack(spacing: 6) {
                        Text(verbatim: proxyHubViewModel.endpointDisplayString())
                            .font(.system(size: 11.5, weight: .regular, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(HimalayaColor.textSecondary(isDark))
                            .lineLimit(1)
                            .truncationMode(.middle)

                        HimalayaLatencyCapsule(
                            tone: proxyCapsule.tone,
                            text: proxyCapsule.text,
                            isDimmed: showProbeCancelLabel
                        )
                    }
                }
                .frame(minHeight: 26)

                MenuBarStatusRow(
                    label: l10n.menuBarDiagnosticsTitle,
                    value: diagnosticsSummary.label,
                    badgeTone: diagnosticsSummary.tone,
                    dotTone: diagnosticsSummary.dotTone,
                    isLoading: diagnosticsSummary.isLoading,
                    monospaced: false,
                    isDark: isDark
                )

                MenuBarStatusRow(
                    label: l10n.menuBarAntigravityTitle,
                    value: directLaunchSummary.label,
                    badgeTone: directLaunchSummary.tone,
                    dotTone: directLaunchSummary.dotTone,
                    monospaced: directLaunchSummary.monospaced,
                    isDark: isDark
                )
            }

            // Inline error slot with Retry & Open Main Window (zero silent failure)
            if let activeError, !activeError.isEmpty {
                let isRetrying = antigravityViewModel.lastLaunchErrorMessage != nil
                    ? (antigravityViewModel.isBusy || isRunning)
                    : proxyHubViewModel.isProbing
                HimalayaErrorCardView(
                    summary: activeError,
                    copyHelpText: l10n.copyError,
                    retryTitle: l10n.retry,
                    isRetrying: isRetrying,
                    onRetry: {
                        if antigravityViewModel.lastLaunchErrorMessage != nil {
                            antigravityViewModel.toggleLaunch(l10n: l10n)
                        } else {
                            proxyHubViewModel.probeToggle(l10n: l10n)
                        }
                    }
                )
            }

            HimalayaRowDivider()

            // Primary quick action: Test/Cancel Proxy (never disabled while probing) + Launch/Cancel/Running Antigravity
            HStack(spacing: 8) {
                MenuBarProbeActionButton(
                    testLabel: l10n.menuBarTestProxy,
                    cancelLabel: l10n.cancel,
                    isProbing: proxyHubViewModel.isProbing,
                    isCancelingMode: showProbeCancelLabel,
                    isConfirmed: proxyHubViewModel.isStatusProbeConfirmed,
                    isDisabled: !proxyHubViewModel.isExternalEndpointValid && !proxyHubViewModel.isProbing
                ) {
                    if preferencesController.isIOEnabled {
                        AppLogCenter.shared.info(
                            category: .app,
                            source: "StatusBarController",
                            "Menu bar quick action: toggle proxy test"
                        )
                    }
                    proxyHubViewModel.probeToggle(l10n: l10n)
                }

                if isGateActive {
                    HimalayaDestructiveButton(
                        l10n.cancelLaunchAntigravity,
                        systemImage: "xmark",
                        prominence: .subtle,
                        fullWidth: true
                    ) {
                        antigravityViewModel.cancelLaunch()
                    }
                } else {
                    let primaryTitle = isRunning
                        ? l10n.agRunning
                        : (isLaunching ? l10n.agLaunching : l10n.launchAntigravity)
                    let primaryIcon = isRunning ? "checkmark" : "play.fill"
                    let primaryDisabled = antigravityViewModel.discoveredApps.isEmpty
                        || antigravityViewModel.isRunningDiagnostics
                        || isRunning
                        || isLaunching
                        || antigravityViewModel.isInstallingHomebrew

                    HimalayaPrimaryButton(
                        primaryTitle,
                        systemImage: primaryIcon,
                        size: .standard,
                        isLoading: isLaunching,
                        isDisabled: primaryDisabled,
                        fullWidth: true
                    ) {
                        if preferencesController.isIOEnabled {
                            AppLogCenter.shared.info(
                                category: .app,
                                source: "StatusBarController",
                                "Menu bar quick action: launch Antigravity"
                            )
                        }
                        antigravityViewModel.toggleLaunch(l10n: l10n)
                    }
                }
            }

            HStack(spacing: 8) {
                HimalayaSecondaryButton(
                    l10n.openHimalaya,
                    systemImage: "macwindow",
                    fullWidth: true
                ) {
                    if preferencesController.isIOEnabled {
                        AppLogCenter.shared.info(
                            category: .app,
                            source: "StatusBarController",
                            "Menu bar quick action: open main window"
                        )
                    }
                    onOpenMainWindow()
                }
                HimalayaSecondaryButton(
                    l10n.quitHimalaya,
                    systemImage: "power",
                    fullWidth: true
                ) {
                    if preferencesController.isIOEnabled {
                        AppLogCenter.shared.info(
                            category: .app,
                            source: "StatusBarController",
                            "Menu bar quick action: quit Himalaya"
                        )
                    }
                    NSApp.terminate(nil)
                }
            }
        }
        .padding(14)
        .frame(width: 332)
        // Intentionally NO opaque `.background(cardSurface)` so native NSPopover translucency & arrow stay seamless.
        .preferredColorScheme(preferencesController.preferredColorScheme)
        .environment(
            \.himalayaTheme,
            HimalayaTheme(
                palette: preferencesController.palette,
                colorScheme: effectiveScheme
            )
        )
        .task(id: activeProbeTaskID) {
            await updateProbeRevealPhase(for: activeProbeTaskID)
        }
    }

    private func updateProbeRevealPhase(for taskID: UInt64) async {
        guard taskID != 0 else {
            probeRevealPhase = .hidden
            return
        }
        probeRevealPhase = .waiting(taskID: taskID)
        do {
            try await Task.sleep(for: .milliseconds(150))
        } catch {
            return
        }
        if !Task.isCancelled && proxyHubViewModel.activeProbeTaskID == taskID {
            probeRevealPhase = .revealed(taskID: taskID)
        }
    }

    private static func diagnosticsPresentation(
        for viewModel: AntigravityViewModel,
        l10n: L10n
    ) -> (label: String, tone: HimalayaBadgeTone, dotTone: StatusDotTone, isLoading: Bool) {
        switch viewModel.diagnosticsMachine.state {
        case .running, .canceling:
            return (l10n.menuBarDiagnosticsRunning, .accent, .neutral, true)
        case .completed(let result):
            switch result.verdict {
            case .ready:
                return (l10n.menuBarDiagnosticsReady, .green, .green, false)
            case .restricted:
                return (l10n.menuBarDiagnosticsRestricted, .amber, .amber, false)
            case .blocked:
                return (l10n.menuBarDiagnosticsBlocked, .red, .red, false)
            }
        case .stale:
            return (l10n.diagVerdictStale, .amber, .amber, false)
        case .untested:
            return (l10n.menuBarDiagnosticsUntested, .neutral, .neutral, false)
        }
    }

    private static func directLaunchPresentation(
        for viewModel: AntigravityViewModel,
        l10n: L10n
    ) -> (label: String, tone: HimalayaBadgeTone, dotTone: StatusDotTone, monospaced: Bool) {
        if viewModel.discoveredApps.isEmpty {
            return (l10n.menuBarAntigravityNotInstalled, .amber, .amber, false)
        }
        switch viewModel.processState {
        case .running(let pid):
            return (l10n.menuBarAntigravityRunning(pid: pid), .green, .green, true)
        case .launching:
            return (l10n.menuBarAntigravityLaunching, .accent, .neutral, false)
        case .notRunning:
            return (l10n.menuBarAntigravityNotRunning, .neutral, .neutral, false)
        }
    }
}

private struct MenuBarStatusRow: View {
    let label: String
    let value: String
    let badgeTone: HimalayaBadgeTone
    let dotTone: StatusDotTone
    var isLoading: Bool = false
    let monospaced: Bool
    let isDark: Bool

    var body: some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(HimalayaColor.textSecondary(isDark))
                .lineLimit(1)

            Spacer(minLength: 6)

            HimalayaBadge(
                value,
                tone: badgeTone,
                leading: .dot(dotTone),
                isLoading: isLoading,
                monospaced: monospaced
            )
        }
        .frame(minHeight: 26)
    }
}

/// Width-locked 34pt menu bar Test / Cancel proxy button aligned with `TelemetryProbeActionButton`.
/// Never disabled while probing so clicking immediately invokes `probeToggle` to cancel.
private struct MenuBarProbeActionButton: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let testLabel: String
    let cancelLabel: String
    let isProbing: Bool
    let isCancelingMode: Bool
    let isConfirmed: Bool
    let isDisabled: Bool
    let action: () -> Void

    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    var body: some View {
        let isDark = colorScheme == .dark
        let increasedContrast = colorSchemeContrast == .increased
        let shape = RoundedRectangle(cornerRadius: HimalayaRadius.control, style: .continuous)
        let green = HimalayaColor.statusGreen(isDark)
        let effectiveHovered = isHovered && !isDisabled
        let iconName = isCancelingMode ? "xmark" : "bolt"

        Button(action: triggerAction) {
            HStack(spacing: 0) {
                LeadingIndicatorSlot(
                    idleContent: .symbol(
                        name: iconName,
                        size: 12,
                        color: HimalayaColor.textSecondary(isDark)
                    ),
                    isLoading: isProbing,
                    isConfirmed: isConfirmed && !isProbing && !isCancelingMode,
                    checkmarkSize: 12,
                    checkmarkColor: green,
                    spinnerTint: HimalayaColor.textSecondary(isDark),
                    trailingSpacing: 6
                )

                ZStack {
                    Text(testLabel)
                        .font(.system(size: 13, weight: .medium))
                        .fixedSize(horizontal: true, vertical: false)
                        .hidden()
                    Text(cancelLabel)
                        .font(.system(size: 13, weight: .medium))
                        .fixedSize(horizontal: true, vertical: false)
                        .hidden()
                    Text(isCancelingMode ? cancelLabel : testLabel)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(HimalayaColor.textPrimary(isDark))
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            .padding(.horizontal, 12)
            .frame(height: HimalayaControlHeight.standard)
            .background(
                effectiveHovered
                    ? HimalayaColor.controlSurfaceHover(isDark)
                    : HimalayaColor.controlSurface(isDark),
                in: shape
            )
            .overlay(
                ZStack {
                    shape.strokeBorder(
                        isConfirmed && !isProbing && !isCancelingMode
                            ? green.opacity(0.65)
                            : HimalayaColor.borderControl(isDark, increasedContrast: increasedContrast),
                        lineWidth: 1
                    )
                    HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused)
                }
            )
            .frame(minHeight: HimalayaHitTarget.minimum)
            .contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .focusEffectDisabled()
        .focused($isFocused)
        .disabled(isDisabled)
        .opacity(isDisabled ? HimalayaOpacity.disabled : 1.0)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: effectiveHovered)
        .onHover { hovering in
            guard !isDisabled else {
                isHovered = false
                return
            }
            isHovered = hovering
        }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }

    private func triggerAction() {
        HimalayaHaptics.tap()
        action()
    }
}

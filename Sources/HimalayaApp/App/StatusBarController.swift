import AppKit
import HimalayaCore
import HimalayaDesign
import HimalayaInfra
import SwiftUI

/// Native AppKit menu bar controller (`NSStatusItem` + lazily mounted `NSPopover`) with live Sentinel alerting.
///
/// Visual alerting policy (Zero Emoji, Zero Vacuous Green, Zero Inline Probing Icons):
/// - `.healthy` / `.neutral`: Quiet monochrome template Himalaya mountain icon (`squareLength`).
/// - `.warning`: Template mountain icon + crisp amber alert dot (`squareLength`).
/// - `.critical`: Template mountain icon + red alert dot + compact localized status label (`variableLength`).
@MainActor
final class StatusBarController: NSObject, NSPopoverDelegate {
    private let preferencesController: AppPreferencesController
    private let proxyHubViewModel: ProxyHubViewModel
    private let proxySentinelViewModel: ProxySentinelViewModel
    private let antigravityViewModel: AntigravityViewModel
    private let onOpenMainWindow: () -> Void
    private let onOpenProxyConfig: () -> Void

    private var statusItem: NSStatusItem?
    private var popover: NSPopover?
    private var outsideClickMonitor: Any?
    private var lastAppliedAlertSnapshot: ProxySentinelAlertSnapshot = .initial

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
        proxySentinelViewModel: ProxySentinelViewModel,
        antigravityViewModel: AntigravityViewModel,
        onOpenMainWindow: @escaping () -> Void,
        onOpenProxyConfig: @escaping () -> Void = {}
    ) {
        self.preferencesController = preferencesController
        self.proxyHubViewModel = proxyHubViewModel
        self.proxySentinelViewModel = proxySentinelViewModel
        self.antigravityViewModel = antigravityViewModel
        self.onOpenMainWindow = onOpenMainWindow
        self.onOpenProxyConfig = onOpenProxyConfig
        super.init()
    }

    func setVisible(_ visible: Bool) {
        if visible {
            ensureStatusItem()
            updateAlertAppearance(proxySentinelViewModel.alertSnapshot)
        } else {
            closePopover()
            if let item = statusItem {
                NSStatusBar.system.removeStatusItem(item)
                statusItem = nil
            }
        }
    }

    func updateAlertAppearance(_ snapshot: ProxySentinelAlertSnapshot) {
        lastAppliedAlertSnapshot = snapshot
        guard let item = statusItem, let button = item.button else { return }

        let l10n = preferencesController.l10n
        switch snapshot.severity {
        case .healthy, .neutral:
            item.length = NSStatusItem.squareLength
            button.image = Self.cachedTemplateImage
            button.title = ""
            button.attributedTitle = NSAttributedString(string: "")
            button.imagePosition = .imageOnly
            button.toolTip = "Himalaya"

        case .warning:
            item.length = NSStatusItem.squareLength
            button.image = Self.makeBadgedMenuBarImage(
                dotColor: NSColor(red: 0.94, green: 0.65, blue: 0.12, alpha: 1.0),
                isDarkBar: Self.isDarkMenuBar(for: button)
            )
            button.title = ""
            button.attributedTitle = NSAttributedString(string: "")
            button.imagePosition = .imageOnly
            if let cause = snapshot.primaryCause {
                button.toolTip = "Himalaya · \(l10n.sentinelAlertBannerTitle(for: cause))"
            } else {
                button.toolTip = "Himalaya"
            }

        case .critical:
            let shortText: String = switch snapshot.menuBarShortTag {
            case .leak: l10n.menuBarShortLeak
            case .offline, .none: l10n.menuBarShortOffline
            }
            let redColor = NSColor(red: 0.92, green: 0.28, blue: 0.28, alpha: 1.0)
            item.length = NSStatusItem.variableLength
            button.image = Self.makeBadgedMenuBarImage(
                dotColor: redColor,
                isDarkBar: Self.isDarkMenuBar(for: button)
            )
            button.imagePosition = .imageLeading
            button.attributedTitle = NSAttributedString(
                string: " \(shortText)",
                attributes: [
                    .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .semibold),
                    .foregroundColor: redColor
                ]
            )
            if let cause = snapshot.primaryCause {
                button.toolTip = "Himalaya · \(l10n.sentinelAlertBannerTitle(for: cause))"
            } else {
                button.toolTip = "Himalaya · \(shortText)"
            }
        }
    }

    private static func isDarkMenuBar(for button: NSStatusBarButton) -> Bool {
        let match = button.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua])
        return match == .darkAqua
    }

    /// Renders a crisp 18x18pt status icon with an upper-right semantic status dot.
    private static func makeBadgedMenuBarImage(dotColor: NSColor, isDarkBar: Bool) -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let image = NSImage(size: size, flipped: false) { rect in
            let glyphTint: NSColor = isDarkBar ? .white : .black
            if let tintedPeak = Self.cachedTemplateImage.copy() as? NSImage {
                tintedPeak.isTemplate = false
                tintedPeak.draw(in: rect)
                glyphTint.set()
                rect.fill(using: .sourceAtop)
            }
            let dotRect = NSRect(x: rect.maxX - 6.5, y: rect.maxY - 6.5, width: 6, height: 6)
            dotColor.setFill()
            NSBezierPath(ovalIn: dotRect).fill()
            return true
        }
        image.isTemplate = false
        image.accessibilityDescription = "Himalaya Alert"
        return image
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
            proxySentinelViewModel: proxySentinelViewModel,
            antigravityViewModel: antigravityViewModel,
            onOpenMainWindow: { [weak self] in
                self?.closePopover()
                self?.onOpenMainWindow()
            },
            onOpenProxyConfig: { [weak self] in
                self?.closePopover()
                self?.onOpenProxyConfig()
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
    @Bindable var proxySentinelViewModel: ProxySentinelViewModel
    @Bindable var antigravityViewModel: AntigravityViewModel
    let onOpenMainWindow: () -> Void
    let onOpenProxyConfig: () -> Void

    @Environment(\.colorScheme) private var systemScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var probeRevealPhase: ProbingRevealPhase = .hidden

    var body: some View {
        let effectiveScheme: ColorScheme = switch preferencesController.appearance {
        case .system: systemScheme
        case .light: .light
        case .dark: .dark
        }
        let isDark = effectiveScheme == .dark
        let l10n = preferencesController.l10n
        let directLaunchSummary = Self.directLaunchPresentation(for: antigravityViewModel, l10n: l10n)
        let alertSnap = proxySentinelViewModel.alertSnapshot
        let activeError = antigravityViewModel.lastLaunchErrorMessage ?? proxyHubViewModel.activeErrorMessage
        let isGateActive = antigravityViewModel.launchGateMachine.isBusy
        let isLaunching = antigravityViewModel.processState.isLaunching
        let isRunning = antigravityViewModel.processState.isRunning
        let activeSweepRunID = proxySentinelViewModel.activeSweepRunID
        let showProbeCancelLabel = probeRevealPhase.isRevealed(for: activeSweepRunID)
        let egressLabel: String = {
            if let egress = proxySentinelViewModel.lastEgress, let country = egress.countryCode {
                return "\(country) · \(egress.maskedIP)"
            }
            return proxyHubViewModel.endpointDisplayString()
        }()

        VStack(alignment: .leading, spacing: 10) {
            // Header: Brand mark + wordmark + static Egress pill (zero inline spinner)
            HStack(spacing: 8) {
                HimalayaPeakMark(style: .micro, size: 18)
                HimalayaWordmark(fontSize: 14)
                Spacer(minLength: 6)
                HimalayaBadge(
                    egressLabel,
                    tone: Self.badgeTone(for: alertSnap.severity),
                    leading: .dot(Self.dotTone(for: alertSnap.severity)),
                    isLoading: false,
                    monospaced: true
                )
            }

            // Sentinel Alert Banner (when warning or critical)
            if let cause = alertSnap.primaryCause,
               (alertSnap.severity == .critical || alertSnap.severity == .warning)
            {
                let isCritical = alertSnap.severity == .critical
                let bannerTint = isCritical ? HimalayaColor.statusRed(isDark) : HimalayaColor.statusAmber(isDark)
                let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)

                HStack(spacing: 8) {
                    HimalayaIcon("exclamationmark.triangle.fill", size: 12)
                        .foregroundStyle(bannerTint)
                        .accessibilityHidden(true)
                    Text(l10n.sentinelAlertBannerTitle(for: cause))
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(HimalayaColor.textPrimary(isDark))
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(bannerTint.opacity(isDark ? 0.16 : 0.10), in: shape)
                .overlay(shape.strokeBorder(bannerTint.opacity(0.42), lineWidth: 1))
            }

            HimalayaRowDivider()

            // Compact 2x2 Dynamic Enabled Targets Grid (first 4 enabled targets, zero inline probing icons)
            let topTargets = Array(proxySentinelViewModel.enabledTargets.prefix(4))
            if !topTargets.isEmpty {
                VStack(spacing: 6) {
                    HStack(spacing: 6) {
                        menuBarTargetCell(topTargets[0], l10n: l10n, isDark: isDark)
                        if topTargets.count > 1 {
                            menuBarTargetCell(topTargets[1], l10n: l10n, isDark: isDark)
                        }
                    }
                    if topTargets.count > 2 {
                        HStack(spacing: 6) {
                            menuBarTargetCell(topTargets[2], l10n: l10n, isDark: isDark)
                            if topTargets.count > 3 {
                                menuBarTargetCell(topTargets[3], l10n: l10n, isDark: isDark)
                            }
                        }
                    }
                }
            }

            // Single-line Honest IPv6 + Timezone + Direct Launch Summary
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text(verbatim: Self.ipv6CompactLabel(proxySentinelViewModel.leakTruthState.ipv6, l10n: l10n))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Self.ipv6CompactColor(proxySentinelViewModel.leakTruthState.ipv6, isDark: isDark))
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    Text(verbatim: Self.timezoneCompactLabel(proxySentinelViewModel.timezoneReport, l10n: l10n))
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                        .lineLimit(1)
                }

                MenuBarStatusRow(
                    label: l10n.menuBarAntigravityTitle,
                    value: directLaunchSummary.label,
                    badgeTone: directLaunchSummary.tone,
                    dotTone: directLaunchSummary.dotTone,
                    monospaced: directLaunchSummary.monospaced,
                    isDark: isDark
                )
            }

            if let activeError, !activeError.isEmpty {
                let isRetrying = antigravityViewModel.lastLaunchErrorMessage != nil
                    ? (antigravityViewModel.isBusy || isRunning)
                    : proxySentinelViewModel.isSweeping
                HimalayaErrorCardView(
                    summary: activeError,
                    copyHelpText: l10n.copyError,
                    retryTitle: l10n.retry,
                    isRetrying: isRetrying,
                    onRetry: {
                        if antigravityViewModel.lastLaunchErrorMessage != nil {
                            antigravityViewModel.toggleLaunch(l10n: l10n)
                        } else {
                            proxySentinelViewModel.toggleSweep(l10n: l10n)
                        }
                    }
                )
            }

            HimalayaRowDivider()

            // Primary quick action row: Width-Locked Probe/Cancel + Launch/Cancel Antigravity
            HStack(spacing: 8) {
                MenuBarProbeActionButton(
                    testLabel: l10n.menuBarTestProxy,
                    cancelLabel: l10n.cancel,
                    confirmedLabel: l10n.sentinelSweepCompletedShort,
                    isProbing: proxySentinelViewModel.isSweeping,
                    isCancelingMode: showProbeCancelLabel,
                    isConfirmed: proxySentinelViewModel.confirmBadge == .sweep && !proxySentinelViewModel.isSweeping,
                    isDisabled: false
                ) {
                    proxySentinelViewModel.toggleSweep(l10n: l10n)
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
                        antigravityViewModel.toggleLaunch(l10n: l10n)
                    }
                }
            }

            HStack(spacing: 8) {
                HimalayaSecondaryButton(
                    l10n.sentinelConfigureProxy,
                    systemImage: "slider.horizontal.3",
                    fullWidth: true
                ) {
                    onOpenProxyConfig()
                }
                HimalayaSecondaryButton(
                    l10n.openHimalaya,
                    systemImage: "macwindow",
                    fullWidth: true
                ) {
                    onOpenMainWindow()
                }
                HimalayaIconButton(
                    systemImage: "power",
                    helpText: l10n.quitHimalaya
                ) {
                    NSApp.terminate(nil)
                }
            }
        }
        .padding(14)
        .frame(width: 344)
        .preferredColorScheme(preferencesController.preferredColorScheme)
        .environment(
            \.himalayaTheme,
            HimalayaTheme(
                palette: preferencesController.palette,
                colorScheme: effectiveScheme
            )
        )
        .task(id: activeSweepRunID) {
            await updateProbeRevealPhase(for: activeSweepRunID)
        }
    }

    @ViewBuilder
    private func menuBarTargetCell(_ target: ProbeTarget, l10n: L10n, isDark: Bool) -> some View {
        let sample = proxySentinelViewModel.latestSampleByTargetID[target.id]
        let isProbing = proxySentinelViewModel.isProbingTarget(target.id)
        let dotColor: Color = switch sample?.status {
        case .ok: HimalayaColor.statusGreen(isDark)
        case .highLatency: HimalayaColor.statusAmber(isDark)
        case .restricted, .unreachable: HimalayaColor.statusRed(isDark)
        case .none: HimalayaColor.textTertiary(isDark)
        }
        let valueText: String = {
            guard let sample else { return "—" }
            switch sample.status {
            case .ok, .highLatency:
                return sample.latencyMs.map { "\($0) ms" } ?? "— ms"
            case .restricted:
                return l10n.sentinelStatusRestricted
            case .unreachable:
                return l10n.sentinelStatusUnreachable
            }
        }()

        HStack(spacing: 6) {
            Circle()
                .fill(dotColor)
                .frame(width: 6.5, height: 6.5)

            Text(verbatim: target.name)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(HimalayaColor.textPrimary(isDark))
                .lineLimit(1)
                .truncationMode(.tail)

            Spacer(minLength: 4)

            Text(verbatim: valueText)
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(sample?.status == .ok || sample == nil ? HimalayaColor.textSecondary(isDark) : dotColor)
                .opacity(isProbing ? 0.42 : 1.0)
                .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isProbing)
                .lineLimit(1)
        }
        .padding(.horizontal, 8)
        .frame(height: 28)
        .frame(maxWidth: .infinity)
        .background(
            HimalayaColor.segmentedTrack(isDark),
            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
        )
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
        if !Task.isCancelled && proxySentinelViewModel.activeSweepRunID == taskID {
            probeRevealPhase = .revealed(taskID: taskID)
        }
    }

    private static func ipv6CompactLabel(_ status: IPv6LeakStatus, l10n: L10n) -> String {
        "IPv6: \(l10n.sentinelLeakIPv6StatusTitle(status))"
    }

    private static func ipv6CompactColor(_ status: IPv6LeakStatus, isDark: Bool) -> Color {
        switch status {
        case .leaked:
            return HimalayaColor.statusRed(isDark)
        case .localInterfaceExposed, .inconclusive:
            return HimalayaColor.statusAmber(isDark)
        case .verifiedClean:
            return HimalayaColor.statusGreen(isDark)
        case .untested, .passiveNoLocalIPv6, .unavailable:
            return HimalayaColor.textSecondary(isDark)
        }
    }

    private static func timezoneCompactLabel(_ tz: TimezoneAlignmentReport, l10n: L10n) -> String {
        switch tz.status {
        case .untested: return "\(l10n.sentinelTimezoneTileTitle): \(l10n.sentinelTimezoneUntested)"
        case .unavailable: return "\(l10n.sentinelTimezoneTileTitle): \(l10n.sentinelTimezoneUnavailable)"
        case .aligned: return "\(l10n.sentinelTimezoneTileTitle): \(l10n.sentinelTimezoneAligned)"
        case .mismatched(let h): return "\(l10n.sentinelTimezoneTileTitle): \(l10n.sentinelTimezoneDeltaBadge(hours: h))"
        }
    }

    private static func badgeTone(for severity: ProxySentinelSeverity) -> HimalayaBadgeTone {
        switch severity {
        case .healthy: return .green
        case .warning: return .amber
        case .critical: return .red
        case .neutral: return .neutral
        }
    }

    private static func dotTone(for severity: ProxySentinelSeverity) -> StatusDotTone {
        switch severity {
        case .healthy: return .green
        case .warning: return .amber
        case .critical: return .red
        case .neutral: return .neutral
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

/// Width-locked 34pt menu bar Test / Cancel / Confirmed button aligned with `SentinelSweepActionButton`.
/// Never disabled while sweeping so clicking immediately cancels.
private struct MenuBarProbeActionButton: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let testLabel: String
    let cancelLabel: String
    let confirmedLabel: String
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
        let red = HimalayaColor.statusRed(isDark)
        let effectiveHovered = isHovered && !isDisabled
        let iconName = isCancelingMode ? "xmark" : "bolt"
        let liveLabel: String = if isCancelingMode {
            cancelLabel
        } else if isConfirmed && !isProbing {
            confirmedLabel
        } else {
            testLabel
        }
        let textColor: Color = if isCancelingMode {
            red
        } else if isConfirmed && !isProbing {
            green
        } else {
            HimalayaColor.textPrimary(isDark)
        }

        Button(action: triggerAction) {
            HStack(spacing: 0) {
                LeadingIndicatorSlot(
                    idleContent: .symbol(
                        name: iconName,
                        size: 12,
                        color: isCancelingMode ? red : HimalayaColor.textSecondary(isDark)
                    ),
                    isLoading: isProbing && !isCancelingMode,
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
                    Text(confirmedLabel)
                        .font(.system(size: 13, weight: .medium))
                        .fixedSize(horizontal: true, vertical: false)
                        .hidden()
                    Text(liveLabel)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(textColor)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            .padding(.horizontal, 12)
            .frame(height: HimalayaControlHeight.standard)
            .background(
                isCancelingMode
                    ? red.opacity(effectiveHovered ? (isDark ? 0.22 : 0.15) : (isDark ? 0.14 : 0.09))
                    : (effectiveHovered
                        ? HimalayaColor.controlSurfaceHover(isDark)
                        : HimalayaColor.controlSurface(isDark)),
                in: shape
            )
            .overlay(
                ZStack {
                    shape.strokeBorder(
                        isCancelingMode
                            ? red.opacity(0.36)
                            : (isConfirmed && !isProbing
                                ? green.opacity(0.65)
                                : HimalayaColor.borderControl(isDark, increasedContrast: increasedContrast)),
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

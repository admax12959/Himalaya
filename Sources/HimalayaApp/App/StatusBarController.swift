import AppKit
import HimalayaCore
import HimalayaDesign
import HimalayaInfra
import SwiftUI

/// Native AppKit menu bar controller (`NSStatusItem` + lazily mounted `NSPopover`).
/// Modeled on Ice / Maccy architecture to eliminate SwiftUI `MenuBarExtra` KVO loops
/// and zero out background DisplayLink / `@Observable` overhead while the popover is closed.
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
            return composite
        }
        if let fallback = NSImage(systemSymbolName: "mountain.2.fill", accessibilityDescription: "Himalaya") {
            fallback.isTemplate = true
            return fallback
        }
        composite.isTemplate = true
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
        // Release SwiftUI hosting tree immediately so closed popover incurs zero DisplayLink or Observation cost.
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
            button.sendAction(on: [.leftMouseDown, .rightMouseUp])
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
        let fittingHeight = max(hostingController.view.fittingSize.height, 148)
        activePopover.contentSize = NSSize(width: 320, height: fittingHeight)

        activePopover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        activePopover.contentViewController?.view.window?.makeKey()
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

    var body: some View {
        let effectiveScheme: ColorScheme = switch preferencesController.appearance {
        case .system: systemScheme
        case .light: .light
        case .dark: .dark
        }
        let isDark = effectiveScheme == .dark
        let l10n = preferencesController.l10n

        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                HimalayaPeakMark(style: .micro, size: 18)
                HimalayaWordmark(fontSize: 14)
                Spacer(minLength: 8)
                StatusPill(
                    tone: proxyHubViewModel.statusPillTone,
                    text: proxyHubViewModel.statusPillText(l10n: l10n),
                    isLoading: proxyHubViewModel.isManualProbing,
                    isConfirmed: proxyHubViewModel.isStatusProbeConfirmed,
                    compact: true
                ) {
                    if preferencesController.isIOEnabled {
                        AppLogCenter.shared.info(
                            category: .app,
                            source: "StatusBarController",
                            "Menu bar quick action: probe proxy"
                        )
                    }
                    proxyHubViewModel.testProxy(l10n: l10n)
                }
            }

            HimalayaRowDivider()

            HimalayaPrimaryButton(
                l10n.launchAntigravity,
                systemImage: "play.fill",
                size: .standard,
                isLoading: antigravityViewModel.isLaunching,
                isDisabled: antigravityViewModel.discoveredApps.isEmpty || (antigravityViewModel.isBusy && !antigravityViewModel.isLaunching),
                fullWidth: true
            ) {
                if preferencesController.isIOEnabled {
                    AppLogCenter.shared.info(
                        category: .app,
                        source: "StatusBarController",
                        "Menu bar quick action: launch Antigravity"
                    )
                }
                antigravityViewModel.launchAntigravity(l10n: l10n)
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
        .frame(width: 320)
        .background(HimalayaColor.cardSurface(isDark))
        .preferredColorScheme(preferencesController.preferredColorScheme)
        .environment(
            \.himalayaTheme,
            HimalayaTheme(
                palette: preferencesController.palette,
                colorScheme: effectiveScheme
            )
        )
    }
}

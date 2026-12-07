import AppKit
import HimalayaCore
import HimalayaDesign
import HimalayaInfra
import SwiftUI

/// Native AppKit menu bar controller (`NSStatusItem` + lazily mounted `NSPopover`) with live Sentinel alerting.
///
/// Engineering invariants:
/// - **Explicit Lifecycle FSM (`StatusBarPopoverLifecycleMachine`)**: Eliminates status-button
///   double-bounce flicker on `.transient` dismissal and guards against stale `popoverDidClose` races.
/// - **Zero Redundant Redraws (`StatusBarAppearanceKey` + 4-entry badge cache)**: Deduplicates
///   `NSStatusItem` mutations and caches rendered 18×18pt badged `NSImage` assets across callbacks.
/// - **Zero 13pt L-Shaped Rim**: Keeps `hasFullSizeContent = false` (avoiding the macOS 14+
///   `hasFullSizeContent + preferredContentSize` arrow-inset over-expansion bug) and synchronizes
///   the hosting layer's opaque background color with `HimalayaColor.canvas(isDark)`.
/// - **Zero-Cost Closed Popover**: Releases `popover?.contentViewController = nil` immediately on close.
@MainActor
final class StatusBarController: NSObject, NSPopoverDelegate {
    private let preferencesController: AppPreferencesController
    private let proxyHubViewModel: ProxyHubViewModel
    private let proxySentinelViewModel: ProxySentinelViewModel
    private let antigravityViewModel: AntigravityViewModel
    private let usageViewModel: UsageViewModel
    private let logsViewModel: LogsViewModel
    private let computeViewModel: ComputeViewModel?
    private let onOpenMainWindow: @MainActor @Sendable () -> Void
    private let onSelectModule: @MainActor @Sendable (WorkspaceModuleID) -> Void

    private var statusItem: NSStatusItem?
    private var popover: NSPopover?
    private var outsideClickMonitor: GlobalMouseMonitorHandle?
    private var buttonAppearanceObservation: NSKeyValueObservation?
    private var lifecycleMachine = StatusBarPopoverLifecycleMachine()
    private var lastAppliedAlertSnapshot: ProxySentinelAlertSnapshot = .initial
    private var lastAppliedAppearanceKey: StatusBarAppearanceKey?

    private static var badgedImageCache: [StatusBarBadgeCacheKey: NSImage] = [:]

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
        usageViewModel: UsageViewModel,
        logsViewModel: LogsViewModel,
        computeViewModel: ComputeViewModel? = nil,
        onOpenMainWindow: @escaping @MainActor @Sendable () -> Void,
        onSelectModule: @escaping @MainActor @Sendable (WorkspaceModuleID) -> Void
    ) {
        self.preferencesController = preferencesController
        self.proxyHubViewModel = proxyHubViewModel
        self.proxySentinelViewModel = proxySentinelViewModel
        self.antigravityViewModel = antigravityViewModel
        self.usageViewModel = usageViewModel
        self.logsViewModel = logsViewModel
        self.computeViewModel = computeViewModel
        self.onOpenMainWindow = onOpenMainWindow
        self.onSelectModule = onSelectModule
        super.init()
    }

    func setVisible(_ visible: Bool) {
        if visible {
            ensureStatusItem()
            updateAlertAppearance(proxySentinelViewModel.alertSnapshot)
        } else {
            let effects = lifecycleMachine.transition(.visibilityDisabled)
            applyLifecycleEffects(effects)
            buttonAppearanceObservation?.invalidate()
            buttonAppearanceObservation = nil
            lastAppliedAppearanceKey = nil
            if let item = statusItem {
                NSStatusBar.system.removeStatusItem(item)
                statusItem = nil
            }
        }
    }

    func handlePreferencesPresentationChanged() {
        syncPopoverAppearance()
        updateAlertAppearance(lastAppliedAlertSnapshot)
    }

    func updateAlertAppearance(_ snapshot: ProxySentinelAlertSnapshot) {
        lastAppliedAlertSnapshot = snapshot
        guard let item = statusItem, let button = item.button else { return }

        let isDarkBar = Self.isDarkMenuBar(for: button)
        let newKey = StatusBarAppearanceKey(
            severity: snapshot.severity,
            primaryCause: snapshot.primaryCause,
            shortTag: snapshot.menuBarShortTag,
            isDarkMenuBar: isDarkBar,
            language: preferencesController.language
        )
        guard newKey != lastAppliedAppearanceKey else { return }
        lastAppliedAppearanceKey = newKey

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
            button.image = Self.cachedBadgedMenuBarImage(
                key: StatusBarBadgeCacheKey(tone: .warning, isDarkMenuBar: isDarkBar)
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
            button.image = Self.cachedBadgedMenuBarImage(
                key: StatusBarBadgeCacheKey(tone: .critical, isDarkMenuBar: isDarkBar)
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

    func closePopover() {
        let effects = lifecycleMachine.transition(.programmaticCloseRequested)
        applyLifecycleEffects(effects)
        if let popover, popover.isShown {
            removeOutsideClickMonitor()
            popover.performClose(nil)
            popover.contentViewController = nil
        }
    }

    func popoverDidClose(_ notification: Notification) {
        let closedID = lifecycleMachine.activeOpenID ?? 0
        let effects = lifecycleMachine.transition(.popoverDidClose(openID: closedID, nowMs: Self.monotonicNowMs()))
        applyLifecycleEffects(effects)
        if preferencesController.isIOEnabled {
            AppLogCenter.shared.debug(
                category: .app,
                source: "StatusBarController",
                "Menu bar popover closed"
            )
        }
    }

    // MARK: - Status Item Setup & Appearance KVO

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

            buttonAppearanceObservation = button.observe(\.effectiveAppearance, options: [.new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.updateAlertAppearance(self.lastAppliedAlertSnapshot)
                }
            }
        }
        statusItem = item
        lastAppliedAppearanceKey = nil
    }

    @objc private func togglePopover(_ sender: AnyObject?) {
        let effects = lifecycleMachine.transition(.statusButtonClicked(nowMs: Self.monotonicNowMs()))
        applyLifecycleEffects(effects)
    }

    // MARK: - Lifecycle Effect Execution

    private func applyLifecycleEffects(_ effects: [StatusBarPopoverLifecycleMachine.Effect]) {
        for effect in effects {
            switch effect {
            case .openPopover:
                if let button = statusItem?.button {
                    presentPopover(relativeTo: button)
                }
            case .closePopover:
                removeOutsideClickMonitor()
                if let popover, popover.isShown {
                    popover.performClose(nil)
                }
            case .releaseHostingTree:
                removeOutsideClickMonitor()
                // Immediately release SwiftUI hosting tree so closed popover incurs zero DisplayLink or Observation cost.
                popover?.contentViewController = nil
            }
        }
    }

    private func presentPopover(relativeTo button: NSStatusBarButton) {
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

        let rootView = MenuBarPopoverContainerView(
            preferencesController: preferencesController,
            proxyHubViewModel: proxyHubViewModel,
            proxySentinelViewModel: proxySentinelViewModel,
            antigravityViewModel: antigravityViewModel,
            usageViewModel: usageViewModel,
            logsViewModel: logsViewModel,
            computeViewModel: computeViewModel,
            onSelectModule: { [weak self] moduleID in
                self?.closePopover()
                self?.onSelectModule(moduleID)
            },
            onOpenMainWindow: { [weak self] in
                self?.closePopover()
                self?.onOpenMainWindow()
            }
        )
        let hostingController = NSHostingController(rootView: rootView)
        hostingController.sizingOptions = .preferredContentSize
        hostingController.view.wantsLayer = true

        activePopover.contentViewController = hostingController
        syncPopoverAppearance()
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

    private func syncPopoverAppearance() {
        guard let activePopover = popover else { return }
        let isDark: Bool
        switch preferencesController.appearance {
        case .system:
            activePopover.appearance = nil
            let effective = NSApp?.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua])
            isDark = (effective == .darkAqua)
        case .light:
            activePopover.appearance = NSAppearance(named: .aqua)
            isDark = false
        case .dark:
            activePopover.appearance = NSAppearance(named: .darkAqua)
            isDark = true
        }
        if let hostView = activePopover.contentViewController?.view {
            hostView.wantsLayer = true
            hostView.layer?.backgroundColor = NSColor(HimalayaColor.canvas(isDark)).cgColor
        }
    }

    private func installOutsideClickMonitor() {
        removeOutsideClickMonitor()
        let token = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { [weak self] _ in
            let mouseLocation = NSEvent.mouseLocation
            Task { @MainActor [weak self] in
                guard let self else { return }
                // Avoid racing with clicking the status bar button itself (handled by leftMouseUp).
                if let button = self.statusItem?.button,
                   let buttonWindow = button.window
                {
                    let buttonRectInWindow = button.convert(button.bounds, to: nil)
                    let buttonScreenFrame = buttonWindow.convertToScreen(buttonRectInWindow)
                    if buttonScreenFrame.contains(mouseLocation) {
                        return
                    }
                }
                let effects = self.lifecycleMachine.transition(.outsideClicked(nowMs: Self.monotonicNowMs()))
                self.applyLifecycleEffects(effects)
            }
        }
        if let token {
            outsideClickMonitor = GlobalMouseMonitorHandle(token: token)
        }
    }

    private func removeOutsideClickMonitor() {
        outsideClickMonitor?.invalidate()
        outsideClickMonitor = nil
    }

    // MARK: - Cached Badged Icon Rendering & Monotonic Clock

    private static func isDarkMenuBar(for button: NSStatusBarButton) -> Bool {
        let match = button.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua])
        return match == .darkAqua
    }

    private static func cachedBadgedMenuBarImage(key: StatusBarBadgeCacheKey) -> NSImage {
        if let cached = badgedImageCache[key] {
            return cached
        }
        let dotColor: NSColor = switch key.tone {
        case .warning:
            NSColor(red: 0.94, green: 0.65, blue: 0.12, alpha: 1.0)
        case .critical:
            NSColor(red: 0.92, green: 0.28, blue: 0.28, alpha: 1.0)
        }
        let image = makeBadgedMenuBarImage(dotColor: dotColor, isDarkBar: key.isDarkMenuBar)
        badgedImageCache[key] = image
        return image
    }

    /// Renders a crisp 18×18pt status icon with an upper-right semantic status dot.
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

    private static func monotonicNowMs() -> UInt64 {
        DispatchTime.now().uptimeNanoseconds / 1_000_000
    }
}

/// RAII wrapper ensuring `NSEvent` global monitors are always removed on explicit invalidation or deallocation.
private final class GlobalMouseMonitorHandle {
    private var token: Any?

    init(token: Any) {
        self.token = token
    }

    func invalidate() {
        if let token {
            NSEvent.removeMonitor(token)
            self.token = nil
        }
    }

    deinit {
        if let token {
            NSEvent.removeMonitor(token)
        }
    }
}

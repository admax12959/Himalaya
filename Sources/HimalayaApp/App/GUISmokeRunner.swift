import AppKit
import Foundation
import HimalayaCore
import HimalayaDesign
import HimalayaInfra
import SwiftUI

/// Real-window macOS GUI + DisplayLink automated smoke engine (`--gui-smoke`).
///
/// Host Safety Red Line (`AGENTS.md` §3):
/// - Runs strictly with `enableIO: false` and `enableDiskPersistence: false`.
/// - Never touches `/Applications/Antigravity.app`, LaunchAgents, user proxy services, or disk config.
///
/// Exercises real `NSApplication`, real `.titled` `NSWindow` with `WindowChromeConfigurator` and
/// system traffic lights, real `NSHostingView` frames driven by `CVDisplayLink`/`CADisplayLink`,
/// module switching, `SidebarMachine` collapse/expand & resize hysteresis, and traffic-light alignment.
@MainActor
enum GUISmokeRunner {
    static func run() -> Never {
        let app = NSApplication.shared
        let delegate = GUISmokeAppDelegate()
        app.delegate = delegate
        app.run()
        exit(0)
    }
}

private struct GUISmokeReport: Codable, Sendable {
    struct TrafficLightMetrics: Codable, Sendable {
        let closePresent: Bool
        let miniaturizePresent: Bool
        let zoomPresent: Bool
        let centerYFromTop: Double
        let zoomMaxX: Double
        let withinTitlebarBand: Bool
        let clearsTrafficLightSafeZone: Bool
    }

    let guiSmoke: String
    let modulesVisited: [String]
    let manualCollapseOK: Bool
    let manualExpandOK: Bool
    let autoCollapseAt640OK: Bool
    let autoExpandAt900OK: Bool
    let collapsedIconRailOK: Bool
    let collapsedIconRailAudits: Int
    let windowBackgroundDragDisabled: Bool
    let unifiedCompactToolbarConfigured: Bool
    let appearanceSyncOK: Bool
    let scrollViewsChecked: Int
    let allOverlayScrollersOK: Bool
    let trafficLights: TrafficLightMetrics
    let elapsedMs: Int
    let failures: [String]
}

@MainActor
@Observable
private final class GUISmokeState {
    let preferencesController: AppPreferencesController
    let managedProxyViewModel: ProxyHubViewModel
    let externalProxyViewModel: ProxyHubViewModel
    let antigravityViewModel: AntigravityViewModel
    let usageViewModel: UsageViewModel
    let logsViewModel: LogsViewModel
    let appUpdateViewModel: AppUpdateViewModel
    let navigation: WorkspaceNavigationState
    var useExternalProxy: Bool = false

    var activeProxyViewModel: ProxyHubViewModel {
        useExternalProxy ? externalProxyViewModel : managedProxyViewModel
    }

    init() {
        let prefs = AppPreferences(
            appearance: .light,
            palette: .alpenglow,
            language: .en,
            autoCollapseSidebar: true,
            menuBarEnabled: false,
            launchAtLogin: false
        )
        self.preferencesController = AppPreferencesController(
            enableDiskPersistence: false,
            overridePreferences: prefs
        )

        let sampleNodes = [
            SingBoxParsedNode(
                tag: "Smoke-AnyTLS-01",
                protocolType: "anytls",
                server: "smoke1.example.invalid",
                serverPort: 443,
                transport: .tcp,
                outboundJSON: [:]
            ),
            SingBoxParsedNode(
                tag: "Smoke-VLESS-02",
                protocolType: "vless",
                server: "smoke2.example.invalid",
                serverPort: 443,
                transport: .tcp,
                outboundJSON: [:]
            )
        ]

        var managedCfg = ProxyConfig()
        managedCfg.sourceMode = .managedSingBox
        managedCfg.host = "127.0.0.1"
        managedCfg.mixedPort = 2081
        managedCfg.socksPort = 2081
        managedCfg.httpPort = 2081
        managedCfg.httpsPort = 2081
        managedCfg.selectedSourceAppPath = "/tmp/MockAntigravity.app"

        var externalCfg = managedCfg
        externalCfg.sourceMode = .external
        externalCfg.preset = .clashVerge
        externalCfg.mixedPort = 7897
        externalCfg.socksPort = 7897
        externalCfg.httpPort = 7897
        externalCfg.httpsPort = 7897

        let profile = SingBoxProfileConfig(
            listenPort: 2081,
            routingMode: .failClosed2081,
            parsedNodes: sampleNodes,
            autoStartOnLogin: false
        )

        let sbStatus = ManagedSingBoxStatus(
            isInstalled: true,
            version: .v1_14,
            isRunning: true,
            runningPID: 99_999,
            hasValidConfig: true,
            isLaunchAgentEnabled: false,
            isManuallyPaused: false,
            localImportCandidatePath: nil
        )

        let health = ProxyHealthReport(
            isHealthy: true,
            latencyMs: 12,
            socksReachable: true,
            httpReachable: true,
            httpsReachable: true
        )

        let managedVM = ProxyHubViewModel(
            enableIO: false,
            overrideConfig: managedCfg,
            overrideProfile: profile,
            overrideSingBoxStatus: sbStatus,
            overrideHealth: health
        )
        let externalVM = ProxyHubViewModel(
            enableIO: false,
            overrideConfig: externalCfg,
            overrideProfile: profile,
            overrideSingBoxStatus: sbStatus,
            overrideHealth: health
        )
        let mockApps = [
            DiscoveredApp(
                name: "Antigravity",
                path: "/tmp/MockAntigravity.app",
                bundleIdentifier: "com.example.mock.antigravity",
                version: "0.0.0-smoke"
            )
        ]

        self.managedProxyViewModel = managedVM
        self.externalProxyViewModel = externalVM
        self.antigravityViewModel = AntigravityViewModel(
            proxyHub: managedVM,
            enableIO: false,
            overrideDiscoveredApps: mockApps,
            overrideRuntimeExists: true,
            overrideHomebrewAvailable: true
        )
        let usageSample = UsageAggregateSnapshot.smokeSample
        self.usageViewModel = UsageViewModel(
            proxyHub: managedVM,
            enableIO: false,
            overrideSnapshot: usageSample,
            overridePricingBaseline: .remoteCached(source: .modelsDev, isStale: false),
            overridePricingRefreshedAt: usageSample.generatedAt.addingTimeInterval(-120),
            overrideReferenceDate: usageSample.generatedAt
        )
        self.logsViewModel = LogsViewModel(
            preferencesController: self.preferencesController,
            enableIO: false,
            overrideSnapshot: LogsViewModel.makeSampleSnapshot(minimumLevel: .info, evictedCount: 18)
        )
        self.appUpdateViewModel = AppUpdateViewModel(
            enableIO: false,
            overrideVersion: "0.6.1",
            overrideBuild: "61"
        )
        self.navigation = WorkspaceNavigationState()
    }
}

@MainActor
private final class SidebarLayoutRecorder {
    var railFrame: CGRect?
    var dividerFrame: CGRect?
    var toggleFrame: CGRect?
    var navButtonFrames: [WorkspaceModuleID: CGRect] = [:]
    var navIconFrames: [WorkspaceModuleID: CGRect] = [:]

    func record(_ element: SidebarLayoutElement, frame: CGRect) {
        switch element {
        case .rail:
            railFrame = frame
        case .divider:
            dividerFrame = frame
        case .toggle:
            toggleFrame = frame
        case .navButton(let moduleID):
            navButtonFrames[moduleID] = frame
        case .navIcon(let moduleID):
            navIconFrames[moduleID] = frame
        }
    }
}

private struct GUISmokeRootView: View {
    @Bindable var state: GUISmokeState
    @Bindable var navigation: WorkspaceNavigationState
    let layoutProbe: SidebarLayoutProbe
    @Environment(\.colorScheme) private var systemScheme
    @State private var isFullScreen = false

    var body: some View {
        let proxyVM = state.activeProxyViewModel
        let l10n = state.preferencesController.l10n
        let effectiveScheme: ColorScheme = switch state.preferencesController.appearance {
        case .system: systemScheme
        case .light: .light
        case .dark: .dark
        }
        let theme = HimalayaTheme(palette: state.preferencesController.palette, colorScheme: effectiveScheme)
        let moduleBadges: [WorkspaceModuleID: StatusDotTone] = {
            var badges: [WorkspaceModuleID: StatusDotTone] = [:]
            if let proxyBadge = proxyVM.sidebarBadgeTone {
                badges[.proxy] = proxyBadge
            }
            if let usageBadge = state.usageViewModel.sidebarBadgeTone {
                badges[.usage] = usageBadge
            }
            if let updateBadge = state.appUpdateViewModel.sidebarBadgeTone {
                badges[.settings] = updateBadge
            }
            return badges
        }()

        AppShellView(
            selectedModule: $navigation.selectedModule,
            sidebarMachine: $navigation.sidebarMachine,
            autoCollapseSidebar: state.preferencesController.autoCollapseSidebar,
            isFullScreen: isFullScreen,
            l10n: l10n,
            moduleBadges: moduleBadges
        ) { moduleID in
            switch moduleID {
            case .proxy:
                ProxyHubModuleView(viewModel: proxyVM, l10n: l10n)
            case .antigravity:
                AntigravityModuleView(viewModel: state.antigravityViewModel, l10n: l10n)
            case .usage:
                UsageModuleView(viewModel: state.usageViewModel, l10n: l10n)
            case .logs:
                LogsModuleView(viewModel: state.logsViewModel, l10n: l10n)
            case .settings:
                SettingsModuleView(
                    preferencesController: state.preferencesController,
                    appUpdateViewModel: state.appUpdateViewModel,
                    l10n: l10n
                )
            }
        }
        .background(
            WindowChromeConfigurator(
                isFullScreen: $isFullScreen,
                appearance: state.preferencesController.appearance,
                isDark: effectiveScheme == .dark
            )
        )
        .preferredColorScheme(state.preferencesController.preferredColorScheme)
        .environment(\.himalayaTheme, theme)
        .environment(\.sidebarLayoutProbe, layoutProbe)
    }
}

@MainActor
private final class GUISmokeAppDelegate: NSObject, NSApplicationDelegate {
    private let startTime = Date()
    private let state = GUISmokeState()
    private let layoutRecorder = SidebarLayoutRecorder()
    private var expandedIconMidXs: [WorkspaceModuleID: CGFloat] = [:]
    private var window: NSWindow?
    private var modulesVisited: [String] = []
    private var manualCollapseOK = false
    private var manualExpandOK = false
    private var autoCollapseAt640OK = false
    private var autoExpandAt900OK = false
    private var collapsedIconRailOK = true
    private var collapsedIconRailAudits = 0
    private var collapsedIconRailFailures: [String] = []
    private var scrollViewsChecked = 0
    private var allOverlayScrollersOK = true
    private var scrollerFailures: [String] = []
    private var appearanceDarkOK = false
    private var appearanceSystemOK = false
    private var appearanceLightOK = false
    private var appearanceSyncOK = false
    private var appearanceSyncFailures: [String] = []
    private var completed = false

    private func verifyDirectSyncAppearance(for win: NSWindow) -> Bool {
        let originalAppearance = win.appearance
        let originalBackgroundColor = win.backgroundColor
        var ok = true

        WindowChromeConfigurator.syncAppearance(window: win, appearance: .dark, isDark: true)
        if win.appearance?.name != .darkAqua {
            ok = false
            appearanceSyncFailures.append(
                "Direct syncAppearance(.dark) expected .darkAqua, got \(String(describing: win.appearance?.name))"
            )
        }
        if let darkBG = win.backgroundColor.usingColorSpace(.sRGB), darkBG.redComponent >= 0.25 {
            ok = false
            appearanceSyncFailures.append(
                "Direct syncAppearance(.dark) expected dark canvas backgroundColor, got red=\(darkBG.redComponent)"
            )
        }

        WindowChromeConfigurator.syncAppearance(window: win, appearance: .system, isDark: false)
        if win.appearance != nil {
            ok = false
            appearanceSyncFailures.append(
                "Direct syncAppearance(.system) expected nil appearance, got \(String(describing: win.appearance?.name))"
            )
        }
        let systemEffectiveAppearance = win.effectiveAppearance
        let expectedSystemIsDark = systemEffectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        var resolvedSystemBG: NSColor?
        systemEffectiveAppearance.performAsCurrentDrawingAppearance {
            resolvedSystemBG = win.backgroundColor.usingColorSpace(.sRGB)
        }
        let expectedSystemCanvas = NSColor(HimalayaColor.canvas(expectedSystemIsDark)).usingColorSpace(.sRGB)
        if let resolvedSystemBG, let expectedSystemCanvas {
            let matchesExpected =
                abs(resolvedSystemBG.redComponent - expectedSystemCanvas.redComponent) < 0.02 &&
                abs(resolvedSystemBG.greenComponent - expectedSystemCanvas.greenComponent) < 0.02 &&
                abs(resolvedSystemBG.blueComponent - expectedSystemCanvas.blueComponent) < 0.02
            if !matchesExpected {
                ok = false
                appearanceSyncFailures.append(
                    "Direct syncAppearance(.system) expected \(expectedSystemIsDark ? "dark" : "light") canvas matching window.effectiveAppearance, got red=\(resolvedSystemBG.redComponent)"
                )
            }
        } else {
            ok = false
            appearanceSyncFailures.append("Direct syncAppearance(.system) failed to resolve dynamic backgroundColor in sRGB")
        }
        if let darkApp = NSAppearance(named: .darkAqua), let lightApp = NSAppearance(named: .aqua) {
            var dynamicDarkBG: NSColor?
            var dynamicLightBG: NSColor?
            darkApp.performAsCurrentDrawingAppearance {
                dynamicDarkBG = win.backgroundColor.usingColorSpace(.sRGB)
            }
            lightApp.performAsCurrentDrawingAppearance {
                dynamicLightBG = win.backgroundColor.usingColorSpace(.sRGB)
            }
            if let dynamicDarkBG, dynamicDarkBG.redComponent >= 0.25 {
                ok = false
                appearanceSyncFailures.append(
                    "Direct syncAppearance(.system) dynamic provider under .darkAqua expected dark canvas, got red=\(dynamicDarkBG.redComponent)"
                )
            }
            if let dynamicLightBG, dynamicLightBG.redComponent <= 0.85 {
                ok = false
                appearanceSyncFailures.append(
                    "Direct syncAppearance(.system) dynamic provider under .aqua expected light canvas, got red=\(dynamicLightBG.redComponent)"
                )
            }
        }

        WindowChromeConfigurator.syncAppearance(window: win, appearance: .light, isDark: false)
        if win.appearance?.name != .aqua {
            ok = false
            appearanceSyncFailures.append(
                "Direct syncAppearance(.light) expected .aqua, got \(String(describing: win.appearance?.name))"
            )
        }

        win.appearance = originalAppearance
        win.backgroundColor = originalBackgroundColor
        return ok
    }

    private func auditOverlayScrollers(context label: String) {
        guard let rootView = window?.contentView else {
            allOverlayScrollersOK = false
            scrollerFailures.append("[\(label)] Missing window contentView during scroller audit")
            return
        }
        rootView.layoutSubtreeIfNeeded()
        let scrollViews = collectScrollViews(in: rootView)
        guard !scrollViews.isEmpty else {
            allOverlayScrollersOK = false
            scrollerFailures.append("[\(label)] Expected at least 1 NSScrollView, found 0")
            return
        }
        for (index, scrollView) in scrollViews.enumerated() {
            scrollViewsChecked += 1
            if scrollView.scrollerStyle != .overlay || !scrollView.autohidesScrollers {
                allOverlayScrollersOK = false
                scrollerFailures.append(
                    "[\(label)] NSScrollView[\(index)] violated overlay contract (scrollerStyle=\(scrollView.scrollerStyle.rawValue), autohidesScrollers=\(scrollView.autohidesScrollers))"
                )
            }
        }
    }

    private func captureContentBitmap(of contentView: NSView) -> NSBitmapImageRep? {
        let bounds = contentView.bounds
        guard bounds.width >= 64, bounds.height >= 64 else {
            return nil
        }
        let scale: CGFloat = 2.0
        let pixelW = Int(bounds.width * scale)
        let pixelH = Int(bounds.height * scale)
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixelW,
            pixelsHigh: pixelH,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            return nil
        }
        bitmap.size = bounds.size
        NSGraphicsContext.saveGraphicsState()
        if let ctx = NSGraphicsContext(bitmapImageRep: bitmap) {
            NSGraphicsContext.current = ctx
            ctx.imageInterpolation = .high
            contentView.displayIgnoringOpacity(bounds, in: ctx)
        }
        NSGraphicsContext.restoreGraphicsState()
        return bitmap
    }

    private func countVisiblePixels(
        in shellRect: CGRect,
        contentView: NSView,
        bitmap: NSBitmapImageRep,
        backgroundColor: NSColor
    ) -> Int {
        let bounds = contentView.bounds
        guard bounds.width > 0, bounds.height > 0,
              let bg = backgroundColor.usingColorSpace(.sRGB) else {
            return 0
        }
        let scaleX = CGFloat(bitmap.pixelsWide) / bounds.width
        let scaleY = CGFloat(bitmap.pixelsHigh) / bounds.height

        // NSBitmapImageRep pixel y=0 is at the top of the image; shellRect y=0 is also top-down.
        let minPX = max(0, Int(floor(shellRect.minX * scaleX)))
        let maxPX = min(bitmap.pixelsWide, Int(ceil(shellRect.maxX * scaleX)))
        let minPY = max(0, Int(floor(shellRect.minY * scaleY)))
        let maxPY = min(bitmap.pixelsHigh, Int(ceil(shellRect.maxY * scaleY)))
        guard minPX < maxPX, minPY < maxPY else { return 0 }

        var nonBackgroundPixels = 0
        for py in minPY..<maxPY {
            for px in minPX..<maxPX {
                guard let pixel = bitmap.colorAt(x: px, y: py)?.usingColorSpace(.sRGB) else { continue }
                let diff = max(
                    abs(pixel.redComponent - bg.redComponent),
                    max(
                        abs(pixel.greenComponent - bg.greenComponent),
                        abs(pixel.blueComponent - bg.blueComponent)
                    )
                )
                if diff >= 0.08 {
                    nonBackgroundPixels += 1
                }
            }
        }
        return nonBackgroundPixels
    }

    private func auditCollapsedIconRail(context label: String) {
        collapsedIconRailAudits += 1
        guard let win = window, let contentView = win.contentView else {
            collapsedIconRailOK = false
            collapsedIconRailFailures.append("[\(label)] Missing window/contentView during collapsed icon rail audit")
            return
        }

        contentView.layoutSubtreeIfNeeded()
        win.displayIfNeeded()

        if AppShellMetrics.collapsedRailWidth < AppShellMetrics.trafficLightClearance {
            collapsedIconRailOK = false
            collapsedIconRailFailures.append(
                "[\(label)] collapsedRailWidth (\(AppShellMetrics.collapsedRailWidth)) < trafficLightClearance (\(AppShellMetrics.trafficLightClearance))"
            )
        }

        let expectedRailWidth = AppShellMetrics.collapsedRailWidth
        let expectedCenterX = expectedRailWidth / 2.0

        if let rail = layoutRecorder.railFrame {
            if abs(rail.width - expectedRailWidth) > 1.5 {
                collapsedIconRailOK = false
                collapsedIconRailFailures.append(
                    "[\(label)] sidebar.rail width (\(rail.width)) != expected \(expectedRailWidth)"
                )
            }
            if rail.height < 200.0 {
                collapsedIconRailOK = false
                collapsedIconRailFailures.append(
                    "[\(label)] sidebar.rail height (\(rail.height)) unexpectedly collapsed"
                )
            }
            if abs(rail.minX) > 1.5 {
                collapsedIconRailOK = false
                collapsedIconRailFailures.append(
                    "[\(label)] sidebar.rail minX (\(rail.minX)) not anchored at window leading edge"
                )
            }
        } else {
            collapsedIconRailOK = false
            collapsedIconRailFailures.append("[\(label)] Missing sidebar.rail geometry while collapsed")
        }

        if let divider = layoutRecorder.dividerFrame {
            if abs(divider.width - 1.0) > 0.5 || divider.height < 200.0 {
                collapsedIconRailOK = false
                collapsedIconRailFailures.append(
                    "[\(label)] Full-height 1px shell divider missing/collapsed (frame=\(divider))"
                )
            }
            if abs(divider.minX - expectedRailWidth) > 1.5 {
                collapsedIconRailOK = false
                collapsedIconRailFailures.append(
                    "[\(label)] Shell divider minX (\(divider.minX)) misaligned with collapsedRailWidth (\(expectedRailWidth))"
                )
            }
        } else {
            collapsedIconRailOK = false
            collapsedIconRailFailures.append("[\(label)] Missing 1px shell divider geometry while collapsed")
        }

        let isDark = state.preferencesController.appearance == .dark
        let sidebarBG = NSColor(HimalayaColor.sidebarSurface(isDark))
        let contentBitmap = captureContentBitmap(of: contentView)
        if contentBitmap == nil {
            collapsedIconRailOK = false
            collapsedIconRailFailures.append("[\(label)] Failed to capture live contentView bitmap for pixel verification")
        }
        var buttonMidYs: [CGFloat] = []

        for module in WorkspaceModuleRegistry.allModules {
            let identifier = "sidebar.nav.\(module.id.rawValue)"
            guard let buttonRect = layoutRecorder.navButtonFrames[module.id] else {
                collapsedIconRailOK = false
                collapsedIconRailFailures.append("[\(label)] Missing collapsed nav button geometry for \(identifier)")
                continue
            }
            if buttonRect.width < HimalayaControlHeight.standard - 1.0 || buttonRect.height < HimalayaControlHeight.standard - 1.0 {
                collapsedIconRailOK = false
                collapsedIconRailFailures.append(
                    "[\(label)] Collapsed nav button \(identifier) has invalid size \(buttonRect.size)"
                )
            }
            if buttonRect.minX < -0.5 || buttonRect.maxX > expectedRailWidth + 0.5 {
                collapsedIconRailOK = false
                collapsedIconRailFailures.append(
                    "[\(label)] Collapsed nav button \(identifier) horizontal bounds (\(buttonRect.minX)...\(buttonRect.maxX)) outside 0...\(expectedRailWidth)"
                )
            }
            if abs(buttonRect.midX - expectedCenterX) > 1.5 {
                collapsedIconRailOK = false
                collapsedIconRailFailures.append(
                    "[\(label)] Collapsed nav button \(identifier) midX (\(buttonRect.midX)) off-center from \(expectedCenterX)"
                )
            }
            if buttonRect.minY < -1.0 || buttonRect.maxY > contentView.bounds.height + 1.0 {
                collapsedIconRailOK = false
                collapsedIconRailFailures.append(
                    "[\(label)] Collapsed nav button \(identifier) vertically outside window bounds (\(buttonRect))"
                )
            }
            buttonMidYs.append(buttonRect.midY)

            guard let iconRect = layoutRecorder.navIconFrames[module.id] else {
                collapsedIconRailOK = false
                collapsedIconRailFailures.append("[\(label)] Missing collapsed icon geometry for \(identifier)")
                continue
            }
            if abs(iconRect.midX - expectedCenterX) > 1.0 {
                collapsedIconRailOK = false
                collapsedIconRailFailures.append(
                    "[\(label)] Collapsed icon \(identifier) midX (\(iconRect.midX)) drifted from \(expectedCenterX)"
                )
            }
            if let expandedMidX = expandedIconMidXs[module.id], abs(iconRect.midX - expandedMidX) > 0.5 {
                collapsedIconRailOK = false
                collapsedIconRailFailures.append(
                    "[\(label)] Icon \(identifier) jumped horizontally on collapse (expanded=\(expandedMidX), collapsed=\(iconRect.midX))"
                )
            }
            if let contentBitmap {
                let visiblePixels = countVisiblePixels(
                    in: iconRect,
                    contentView: contentView,
                    bitmap: contentBitmap,
                    backgroundColor: sidebarBG
                )
                if visiblePixels < 12 {
                    collapsedIconRailOK = false
                    collapsedIconRailFailures.append(
                        "[\(label)] Collapsed icon \(identifier) rendered invisible/blank (visiblePixels=\(visiblePixels), rect=\(iconRect), bounds=\(contentView.bounds))"
                    )
                }
            }
        }

        let sortedYs = buttonMidYs.sorted()
        if sortedYs.count >= 2 {
            for idx in 1..<sortedYs.count where sortedYs[idx] - sortedYs[idx - 1] < HimalayaControlHeight.standard - 1.0 {
                collapsedIconRailOK = false
                collapsedIconRailFailures.append(
                    "[\(label)] Collapsed icon buttons overlap vertically (midYs=\(sortedYs))"
                )
                break
            }
        }

        if let toggle = layoutRecorder.toggleFrame {
            if toggle.minX < expectedRailWidth - 0.5 {
                collapsedIconRailOK = false
                collapsedIconRailFailures.append(
                    "[\(label)] sidebar.toggle minX (\(toggle.minX)) overlaps collapsed rail / traffic lights (< \(expectedRailWidth))"
                )
            }
        } else {
            collapsedIconRailOK = false
            collapsedIconRailFailures.append("[\(label)] Missing sidebar.toggle geometry while collapsed")
        }
    }

    private func collectScrollViews(in view: NSView) -> [NSScrollView] {
        var result: [NSScrollView] = []
        if let scrollView = view as? NSScrollView {
            result.append(scrollView)
        }
        for subview in view.subviews {
            result.append(contentsOf: collectScrollViews(in: subview))
        }
        return result
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)

        let initialRect = NSRect(x: 120, y: 120, width: 900, height: 640)
        let win = NSWindow(
            contentRect: initialRect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.title = "Himalaya"
        win.minSize = NSSize(width: 640, height: 560)
        WindowChromeConfigurator.configure(window: win)

        let recorder = self.layoutRecorder
        let layoutProbe = SidebarLayoutProbe { element, frame in
            recorder.record(element, frame: frame)
        }
        let hostingView = NSHostingView(
            rootView: GUISmokeRootView(
                state: state,
                navigation: state.navigation,
                layoutProbe: layoutProbe
            )
        )
        hostingView.frame = NSRect(origin: .zero, size: initialRect.size)
        win.contentView = hostingView
        win.center()
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        win.displayIfNeeded()
        self.window = win
        self.modulesVisited.append("proxy:managed")

        // Watchdog guarantees --gui-smoke can never hang indefinitely.
        DispatchQueue.main.asyncAfter(deadline: .now() + 10.0) { [weak self] in
            guard let self, !self.completed else { return }
            fputs("{\"guiSmoke\":\"fail\",\"failures\":[\"Timed out waiting for GUI smoke sequence\"]}\n", stderr)
            fflush(stderr)
            exit(1)
        }

        // Step 1: Audit .proxy:managed scrollers, then switch .proxy from managedSingBox -> external
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) { [weak self] in
            guard let self else { return }
            self.auditOverlayScrollers(context: "proxy:managed")
            self.state.useExternalProxy = true
            self.modulesVisited.append("proxy:external")
            self.window?.displayIfNeeded()
        }

        // Step 2: Audit .proxy:external scrollers, then switch to .antigravity and open Injection Monitor drawer
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.44) { [weak self] in
            guard let self else { return }
            self.auditOverlayScrollers(context: "proxy:external")
            self.state.navigation.selectModule(.antigravity)
            let sampleEvent = InjectionTelemetryEvent(
                id: 1,
                timestamp: Date(),
                kind: .tcpProxy,
                phase: .socks5Handshake,
                hasFakeIP: true,
                pid: 4242,
                latencyMs: 12,
                fakeIPv4: 0xC612_0001,
                port: 443,
                processName: "Antigravity",
                target: "api.example.invalid"
            )
            var sampleStats = InjectionTelemetryStats()
            sampleStats.totalEvents = 1
            sampleStats.proxiedCount = 1
            self.state.antigravityViewModel.injectionMonitor.applySnapshotForTesting(
                InterposeTelemetrySnapshot(
                    generation: 1,
                    receiverState: .listening,
                    entries: [sampleEvent],
                    stats: sampleStats
                )
            )
            self.state.antigravityViewModel.injectionMonitor.openDrawer()
            self.modulesVisited.append("antigravity:drawer")
            self.window?.displayIfNeeded()
        }

        // Step 3: Audit .antigravity + Injection Monitor drawer scrollers, close drawer, then switch to .usage
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.66) { [weak self] in
            guard let self else { return }
            self.auditOverlayScrollers(context: "antigravity:drawer")
            self.state.antigravityViewModel.injectionMonitor.closeDrawer()
            self.state.navigation.selectModule(.usage)
            self.modulesVisited.append("usage")
            self.window?.displayIfNeeded()
        }

        // Step 4: Audit .usage scrollers, then switch to .logs
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.88) { [weak self] in
            guard let self else { return }
            self.auditOverlayScrollers(context: "usage")
            self.state.navigation.selectModule(.logs)
            self.modulesVisited.append("logs")
            self.window?.displayIfNeeded()
        }

        // Step 5: Audit .logs scrollers, then switch to .settings
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.10) { [weak self] in
            guard let self else { return }
            self.auditOverlayScrollers(context: "logs")
            self.state.navigation.selectModule(.settings)
            self.modulesVisited.append("settings")
            self.window?.displayIfNeeded()
        }

        // Step 6: Audit .settings scrollers, snapshot expanded icon centers, then switch back to .proxy (managed) and trigger manual collapse
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.32) { [weak self] in
            guard let self else { return }
            self.auditOverlayScrollers(context: "settings")
            self.expandedIconMidXs = self.layoutRecorder.navIconFrames.mapValues(\.midX)
            self.state.useExternalProxy = false
            self.state.navigation.selectModule(.proxy)
            self.modulesVisited.append("proxy:managed")
            self.state.navigation.toggleSidebar()
            self.manualCollapseOK = self.state.navigation.sidebarMachine.isCollapsed
            self.window?.displayIfNeeded()
        }

        // Step 6b: Wait for 220ms collapse animation to settle, then audit persistent collapsed icon rail geometry & accessibility
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.68) { [weak self] in
            guard let self else { return }
            self.auditCollapsedIconRail(context: "manual-collapse")
        }

        // Step 7: Trigger SidebarMachine manual expand
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.78) { [weak self] in
            guard let self else { return }
            self.state.navigation.toggleSidebar()
            self.manualExpandOK = !self.state.navigation.sidebarMachine.isCollapsed
            self.window?.displayIfNeeded()
        }

        // Step 8: Real window.setFrame 900x640 -> 640x560 (verifies hysteresis auto-collapse)
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.10) { [weak self] in
            guard let self, let win = self.window else { return }
            let cur = win.frame
            let narrow = NSRect(x: cur.origin.x, y: cur.maxY - 560, width: 640, height: 560)
            win.setFrame(narrow, display: true, animate: false)
            win.contentView?.layoutSubtreeIfNeeded()
        }

        // Step 9: Record 640x560 auto-collapse, audit collapsed icon rail, then resize back to 900x640 (verifies lockout-free auto-expand)
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.48) { [weak self] in
            guard let self, let win = self.window else { return }
            self.autoCollapseAt640OK = self.state.navigation.sidebarMachine.isCollapsed
            self.auditCollapsedIconRail(context: "auto-collapse-640x560")
            let cur = win.frame
            let wide = NSRect(x: cur.origin.x, y: cur.maxY - 640, width: 900, height: 640)
            win.setFrame(wide, display: true, animate: false)
            win.contentView?.layoutSubtreeIfNeeded()
        }

        // Step 10: Live SwiftUI + WindowChromeConfigurator appearance transition .dark -> .system -> .light
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.74) { [weak self] in
            guard let self else { return }
            self.state.preferencesController.appearance = .dark
            self.window?.displayIfNeeded()
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 2.92) { [weak self] in
            guard let self, let win = self.window else { return }
            self.appearanceDarkOK = win.appearance?.name == .darkAqua
            if !self.appearanceDarkOK {
                self.appearanceSyncFailures.append(
                    "Live .dark transition expected window.appearance?.name == .darkAqua, got \(String(describing: win.appearance?.name))"
                )
            }
            self.state.preferencesController.appearance = .system
            win.displayIfNeeded()
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 3.10) { [weak self] in
            guard let self, let win = self.window else { return }
            self.appearanceSystemOK = win.appearance == nil
            if !self.appearanceSystemOK {
                self.appearanceSyncFailures.append(
                    "Live .dark -> .system transition expected window.appearance == nil, got \(String(describing: win.appearance?.name))"
                )
            }
            self.state.preferencesController.appearance = .light
            win.displayIfNeeded()
        }

        // Step 11: Validate .light restoration, traffic lights, scrollers, chrome invariants, emit JSON report, and exit cleanly
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.28) { [weak self] in
            self?.finishAndExit()
        }
    }

    private func finishAndExit() {
        guard !completed else { return }
        completed = true

        self.autoExpandAt900OK = !state.navigation.sidebarMachine.isCollapsed
        auditOverlayScrollers(context: "final")

        guard let win = window else {
            fputs("{\"guiSmoke\":\"fail\",\"failures\":[\"Window missing\"]}\n", stderr)
            fflush(stderr)
            exit(1)
        }

        self.appearanceLightOK = win.appearance?.name == .aqua
        if !self.appearanceLightOK {
            appearanceSyncFailures.append(
                "Live .system -> .light transition expected window.appearance?.name == .aqua, got \(String(describing: win.appearance?.name))"
            )
        }
        let directSyncOK = verifyDirectSyncAppearance(for: win)
        self.appearanceSyncOK = appearanceDarkOK && appearanceSystemOK && appearanceLightOK && directSyncOK

        let closeBtn = win.standardWindowButton(.closeButton)
        let miniBtn = win.standardWindowButton(.miniaturizeButton)
        let zoomBtn = win.standardWindowButton(.zoomButton)

        let closePresent = closeBtn != nil && closeBtn?.isHidden == false
        let miniPresent = miniBtn != nil && miniBtn?.isHidden == false
        let zoomPresent = zoomBtn != nil && zoomBtn?.isHidden == false

        let winHeight = win.frame.height
        let closeRect = closeBtn.map { $0.convert($0.bounds, to: nil) } ?? .zero
        let zoomRect = zoomBtn.map { $0.convert($0.bounds, to: nil) } ?? .zero

        let centerYFromTop = Double(winHeight - closeRect.midY)
        let zoomMaxX = Double(zoomRect.maxX)
        let withinTitlebarBand = centerYFromTop >= 8.0 && centerYFromTop <= Double(AppShellMetrics.titlebarHeight)
        let clearsTrafficLightSafeZone = zoomMaxX > 0.0 && zoomMaxX <= Double(AppShellMetrics.trafficLightClearance)

        let backgroundDragDisabled = !win.isMovableByWindowBackground
        let unifiedCompactConfigured = win.toolbar != nil && win.toolbarStyle == .unifiedCompact

        var failures: [String] = []
        if !manualCollapseOK { failures.append("SidebarMachine failed manual collapse") }
        if !manualExpandOK { failures.append("SidebarMachine failed manual expand") }
        if !autoCollapseAt640OK { failures.append("SidebarMachine failed auto-collapse at 640x560") }
        if !autoExpandAt900OK { failures.append("SidebarMachine failed auto-expand recovery at 900x640") }
        if collapsedIconRailAudits < 2 {
            collapsedIconRailOK = false
            failures.append("Expected >= 2 collapsed icon rail audits (manual + auto 640x560), got \(collapsedIconRailAudits)")
        }
        if !collapsedIconRailOK {
            failures.append(contentsOf: collapsedIconRailFailures)
        }
        if zoomMaxX > Double(AppShellMetrics.collapsedRailWidth) {
            collapsedIconRailOK = false
            failures.append("Zoom button maxX (\(zoomMaxX)) exceeds collapsedRailWidth (\(AppShellMetrics.collapsedRailWidth))")
        }
        if !backgroundDragDisabled { failures.append("window.isMovableByWindowBackground was not false") }
        if !unifiedCompactConfigured { failures.append("NSToolbar(.unifiedCompact) not configured") }
        if !appearanceSyncOK {
            if appearanceSyncFailures.isEmpty {
                failures.append("WindowChromeConfigurator.syncAppearance verification failed")
            } else {
                failures.append(contentsOf: appearanceSyncFailures)
            }
        }
        if scrollViewsChecked == 0 {
            allOverlayScrollersOK = false
            failures.append("No NSScrollViews checked during GUI smoke run")
        }
        if !allOverlayScrollersOK {
            failures.append(contentsOf: scrollerFailures)
        }
        if !(closePresent && miniPresent && zoomPresent) {
            failures.append("One or more native traffic-light buttons missing")
        }
        if !withinTitlebarBand {
            failures.append("Traffic-light centerYFromTop (\(centerYFromTop)) outside 40pt top chrome band")
        }
        if !clearsTrafficLightSafeZone {
            failures.append("Zoom button maxX (\(zoomMaxX)) exceeds \(AppShellMetrics.trafficLightClearance)pt clearance")
        }

        let elapsedMs = Int(Date().timeIntervalSince(startTime) * 1000.0)
        let report = GUISmokeReport(
            guiSmoke: failures.isEmpty ? "ok" : "fail",
            modulesVisited: modulesVisited,
            manualCollapseOK: manualCollapseOK,
            manualExpandOK: manualExpandOK,
            autoCollapseAt640OK: autoCollapseAt640OK,
            autoExpandAt900OK: autoExpandAt900OK,
            collapsedIconRailOK: collapsedIconRailOK,
            collapsedIconRailAudits: collapsedIconRailAudits,
            windowBackgroundDragDisabled: backgroundDragDisabled,
            unifiedCompactToolbarConfigured: unifiedCompactConfigured,
            appearanceSyncOK: appearanceSyncOK,
            scrollViewsChecked: scrollViewsChecked,
            allOverlayScrollersOK: allOverlayScrollersOK,
            trafficLights: GUISmokeReport.TrafficLightMetrics(
                closePresent: closePresent,
                miniaturizePresent: miniPresent,
                zoomPresent: zoomPresent,
                centerYFromTop: (centerYFromTop * 100).rounded() / 100,
                zoomMaxX: (zoomMaxX * 100).rounded() / 100,
                withinTitlebarBand: withinTitlebarBand,
                clearsTrafficLightSafeZone: clearsTrafficLightSafeZone
            ),
            elapsedMs: elapsedMs,
            failures: failures
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        do {
            let data = try encoder.encode(report)
            if let json = String(data: data, encoding: .utf8) {
                print(json)
                fflush(stdout)
            }
        } catch {
            fputs("{\"guiSmoke\":\"fail\",\"failures\":[\"Failed to encode report: \(error.localizedDescription)\"]}\n", stderr)
            fflush(stderr)
            win.orderOut(nil)
            win.close()
            exit(1)
        }

        win.orderOut(nil)
        win.close()
        exit(failures.isEmpty ? 0 : 1)
    }
}

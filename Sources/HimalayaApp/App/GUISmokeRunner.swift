import AppKit
import Foundation
import HimalayaCore
import HimalayaDesign
import HimalayaInfra
import SwiftUI

/// Real-window macOS GUI + DisplayLink automated smoke engine (`--gui-smoke`).
///
/// Host Safety Red Line (`AGENTS.md`):
/// - Runs strictly with `enableIO: false`, `enableDiskPersistence: false`, sandbox-isolated
///   `OriginalAppConflictDetector`, and deterministic offline `SmokeMockDiagnosticsService`.
/// - NEVER touches `/Applications/Antigravity.app`, LaunchAgents, host processes, user proxy services, or disk config.
///
/// Enforces all shell & v2 runtime geometry gates:
/// - Persistent `76pt` collapsed icon rail, `1px` opaque divider, `< 0.01pt` icon center stability
/// - Overlay scrollers & `WindowChromeConfigurator.syncAppearance`
/// - Gate 1: 5-page header title `abs(minX_i - minX_j) < 0.5pt`
/// - Gate 2: Antigravity Hero & Diagnostics button `abs(ΔminY) < 0.5pt` at both `640×560` and `900×680`
/// - Gate 3: Settings update row / version / action `abs(ΔminY) < 0.5pt` & `abs(Δheight) < 0.5pt` across 7 FSM states
/// - Gate 4: Logs scroll-pinning (`> 2pt`) preserves reading position on new row insertion & shows `~24pt` back-to-top pill
@MainActor
public enum GUISmokeRunner {
    public static func run() -> Never {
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
    let headerTitleAlignmentOK: Bool
    let antigravityZeroDisplacementOK: Bool
    let settingsUpdateZeroJumpOK: Bool
    let logsScrollPinningOK: Bool
    let narrow640OverflowOK: Bool
    let narrow640Audits: Int
    let proxyA3RightRailAlignmentOK: Bool
    let proxyA3TabAudits: Int
    let trafficLights: TrafficLightMetrics
    let elapsedMs: Int
    let failures: [String]
}

/// Deterministic zero-network mock diagnostic runner for `--gui-smoke`.
/// Strictly emits all 5 `onProbeStarted` and `onProbeCompleted` callbacks in order `0...4`
/// with a brief delay per probe so `--gui-smoke` can sample geometry during `.running` as well as `.completed`.
private struct SmokeMockDiagnosticsService: NetworkDiagnosticsProbing, Sendable {
    let perProbeDelayMs: Int

    init(perProbeDelayMs: Int = 45) {
        self.perProbeDelayMs = perProbeDelayMs
    }

    func runDiagnostics(
        context: NetworkDiagnosticsContext,
        onProbeStarted: @escaping @Sendable (DiagnosticProbeID) async -> Void,
        onProbeCompleted: @escaping @Sendable (DiagnosticProbeResult) async -> Void
    ) async throws -> NetworkDiagnosticsRunOutput {
        let rows: [DiagnosticProbeResult] = [
            DiagnosticProbeResult(
                probe: .localProxyHandshake,
                severity: .pass,
                summary: "SOCKS5 + HTTP · 12 ms",
                detailLines: ["endpoint=\(context.config.normalizedHost):\(context.config.effectiveSocksPort)"],
                latencyMs: 12
            ),
            DiagnosticProbeResult(
                probe: .egressGeo,
                severity: .pass,
                summary: "US · 95 ms",
                detailLines: ["country=US"],
                latencyMs: 95,
                egressIP: "203.0.113.10",
                egressCountryCode: "US"
            ),
            DiagnosticProbeResult(
                probe: .upstreamTLS,
                severity: .pass,
                summary: "HTTPS 204 · 110 ms",
                detailLines: ["gstatic=204", "googleapis=tls-ok"],
                latencyMs: 110
            ),
            DiagnosticProbeResult(
                probe: .dnsAndProtocolPolicy,
                severity: .pass,
                summary: "4 / 4",
                detailLines: ["socks5h=ok", "quic=disabled", "webrtc=disabled", "noProxy=clean"]
            ),
            DiagnosticProbeResult(
                probe: .singleInstance,
                severity: .pass,
                summary: "Ready",
                detailLines: ["conflict=none"]
            )
        ]

        for row in rows {
            try Task.checkCancellation()
            await onProbeStarted(row.probe)
            if perProbeDelayMs > 0 {
                try await Task.sleep(for: .milliseconds(perProbeDelayMs))
            }
            try Task.checkCancellation()
            await onProbeCompleted(row)
        }

        return NetworkDiagnosticsRunOutput(
            rows: rows,
            endpointSummary: "\(context.config.normalizedHost):\(context.config.effectiveSocksPort)",
            elapsedMs: perProbeDelayMs * rows.count
        )
    }
}

@MainActor
@Observable
private final class GUISmokeState {
    let preferencesController: AppPreferencesController
    let proxyHubViewModel: ProxyHubViewModel
    let proxySentinelViewModel: ProxySentinelViewModel
    let antigravityViewModel: AntigravityViewModel
    let usageViewModel: UsageViewModel
    let logsViewModel: LogsViewModel
    let computeViewModel: ComputeViewModel
    let appUpdateViewModel: AppUpdateViewModel
    let navigation: WorkspaceNavigationState

    init() {
        let prefs = AppPreferences(
            appearance: .light,
            palette: .alpenglow,
            language: .en,
            autoCollapseSidebar: true,
            menuBarEnabled: false,
            launchAtLogin: false
        )
        let prefsController = AppPreferencesController(
            enableDiskPersistence: false,
            overridePreferences: prefs
        )
        self.preferencesController = prefsController

        var externalCfg = ProxyConfig()
        externalCfg.preset = .clashVerge
        externalCfg.portMode = .mixed
        externalCfg.host = "127.0.0.1"
        externalCfg.mixedPort = 7897
        externalCfg.socksPort = 7897
        externalCfg.httpPort = 7897
        externalCfg.httpsPort = 7897
        externalCfg.preLaunchGateEnabled = true
        externalCfg.blockUDP = true
        externalCfg.selectedSourceAppPath = "/tmp/MockAntigravity.app"

        let health = ProxyHealthReport(
            isHealthy: true,
            latencyMs: 12,
            socksReachable: true,
            httpReachable: true,
            httpsReachable: true
        )

        let proxyVM = ProxyHubViewModel(
            enableIO: false,
            overrideConfig: externalCfg,
            overrideHealth: health,
            autoStartTasks: false,
            l10nProvider: { prefsController.l10n }
        )

        let mockApps = [
            DiscoveredApp(
                name: "Antigravity",
                path: "/tmp/MockAntigravity.app",
                bundleIdentifier: "com.example.mock.antigravity",
                version: "0.0.0-smoke"
            )
        ]

        // Strictly isolated sandbox conflict detector (NEVER reads host processes or host SingletonLock).
        let sandboxConflictDetector = OriginalAppConflictDetector(
            singletonLockURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("himalaya-gui-smoke-\(UUID().uuidString)/SingletonLock"),
            runningAppsProvider: { [] },
            isPIDAlive: { _ in false }
        )
        let mockDiagnostics = SmokeMockDiagnosticsService(perProbeDelayMs: 45)

        let agVM = AntigravityViewModel(
            proxyHub: proxyVM,
            conflictDetector: sandboxConflictDetector,
            diagnosticsService: mockDiagnostics,
            enableIO: false,
            overrideDiscoveredApps: mockApps,
            overrideHomebrewAvailable: true,
            autoStartTasks: false,
            l10nProvider: { prefsController.l10n }
        )
        proxyVM.onConfigChanged = { [weak agVM] in
            agVM?.handleProxyConfigChanged()
        }

        let usageSample = UsageAggregateSnapshot.smokeSample
        let smokeNow = Date()
        let smokeRoutePath = ProxyRoutePathSnapshot(
            topology: .localLoopbackProxy,
            physicalInterfaces: ["en0"],
            activeTunnelInterfaces: [],
            proxyHandoffLabel: "127.0.0.1:7897",
            localHandoffLatencyMs: 2,
            egressCountryCode: "US",
            egressCity: "Los Angeles",
            egressASNOrg: "AS13335 Cloudflare",
            egressMaskedIP: "203.0.•••.•••",
            edgeColoCode: "LAX",
            tlsVersion: "TLSv1.3",
            httpProtocol: "h2",
            warpStatus: "off",
            edgeLatencyMs: 92,
            hops: [
                RouteHopSnapshot(id: "nic", index: 1, role: "NIC", title: "en0", subtitle: "Physical NIC", latencyMs: 1, severity: .healthy),
                RouteHopSnapshot(id: "proxy", index: 2, role: "Proxy", title: "127.0.0.1:7897", subtitle: "SOCKS5h", latencyMs: 2, severity: .healthy),
                RouteHopSnapshot(id: "egress", index: 3, role: "Egress", title: "US · Los Angeles", subtitle: "AS13335", latencyMs: 92, severity: .healthy),
                RouteHopSnapshot(id: "edge", index: 4, role: "Edge", title: "POP LAX", subtitle: "TLSv1.3 · h2", latencyMs: 98, severity: .healthy)
            ],
            checkedAt: smokeNow
        )
        let smokeRawRouteHops: [TracerouteHop] = [
            TracerouteHop(
                hop: 1,
                ip: "192.0.2.10",
                rttMs: 11.4,
                deltaRttMs: 11.4,
                lossPercent: 0,
                asn: "AS4809",
                org: "China Telecom CN2",
                location: "Shanghai, CN",
                countryCode: "CN",
                latitude: 31.2304,
                longitude: 121.4737,
                carrierTag: "CN2 GIA",
                rdns: "cn2-sha-gw.example.net"
            ),
            TracerouteHop(hop: 2, ip: nil, rttMs: nil, deltaRttMs: nil, lossPercent: 100, isSilent: true),
            TracerouteHop(hop: 3, ip: nil, rttMs: nil, deltaRttMs: nil, lossPercent: 100, isSilent: true),
            TracerouteHop(
                hop: 4,
                ip: "192.0.2.88",
                rttMs: 36.4,
                deltaRttMs: 25.0,
                lossPercent: 0,
                asn: "AS4809",
                org: "China Telecom CN2",
                location: "Tokyo, JP",
                countryCode: "JP",
                latitude: 35.6762,
                longitude: 139.6503,
                carrierTag: "CN2 GIA",
                rdns: "cn2-tyo-gw.example.net"
            ),
            TracerouteHop(
                hop: 5,
                ip: "198.51.100.24",
                rttMs: 138.6,
                deltaRttMs: 102.2,
                lossPercent: 0,
                asn: "AS4809",
                org: "China Telecom CN2",
                location: "Los Angeles, US",
                countryCode: "US",
                latitude: 34.0522,
                longitude: -118.2437,
                carrierTag: "CN2 GIA",
                rdns: "cn2-lax-core.example.net",
                isBottleneck: true
            ),
            TracerouteHop(
                hop: 6,
                ip: "203.0.113.45",
                rttMs: 146.2,
                deltaRttMs: 7.6,
                lossPercent: 0,
                asn: "AS13335",
                org: "Cloudflare, Inc.",
                location: "San Jose, US",
                countryCode: "US",
                latitude: 37.3382,
                longitude: -121.8863,
                carrierTag: "Cloudflare",
                rdns: "sjc-edge.example.net"
            )
        ]
        let smokeDetourEval = OfflineCarrierClassifier.evaluateDetourVerdict(
            hops: smokeRawRouteHops,
            earlyStoppedReason: .targetReached,
            isRestrictedRegion: false
        )
        let smokeRouteReport = RouteTraceReport(
            targetKind: .vpnEgress,
            targetDisplay: "203.0.113.45",
            resolvedIP: "203.0.113.45",
            hops: smokeDetourEval.hops,
            verdict: smokeDetourEval.verdict,
            earlyStoppedReason: .targetReached,
            isPartial: false,
            capturedAt: smokeNow
        )

        var smokeSentinelState = ProxySentinelPersistedState(
            lastEgress: ProxyEgressIdentity(
                maskedIP: "203.0.•••.•••",
                countryCode: "US",
                city: "Los Angeles",
                organization: "AS13335",
                timezoneID: "America/Los_Angeles",
                latencyMs: 92,
                checkedAt: smokeNow
            ),
            lastRoutePath: smokeRoutePath,
            lastPolicy: ProxyPolicyCheckSnapshot(passedCount: 4, totalCount: 4),
            lastIPv6Status: .verifiedClean,
            lastDualPathStatus: .isolated(proxyCountry: "US", directCountry: "CN"),
            lastDirectMaskedIP: "198.51.•••.•••",
            lastSweepDurationMs: 185,
            lastSweepAt: smokeNow,
            events: [
                ProxySentinelEvent(
                    timestamp: smokeNow,
                    severity: .healthy,
                    kind: .sweepCompleted(reachableCount: 4, totalCount: 4, elapsedMs: 185, medianMs: 122)
                )
            ]
        )
        let latencyPattern = [0, 8, -5, 14, 4, -9, 18, 6, -3, 11, -2, 5]
        for (idx, target) in ProbeTargetPresets.builtInTargets.filter(\.isEnabled).enumerated() {
            let baseMs = 96 + idx * 26
            for sampleIdx in 0..<12 {
                let sampleDate = smokeNow.addingTimeInterval(TimeInterval((sampleIdx - 11) * 300))
                smokeSentinelState.appendSample(
                    ProbeTargetSample(
                        targetID: target.id,
                        status: .ok,
                        latencyMs: max(18, baseMs + latencyPattern[sampleIdx]),
                        httpStatusCode: target.expectation == .status204OrOK ? 204 : 200,
                        detail: "HTTP \(target.expectation == .status204OrOK ? 204 : 200)",
                        timestamp: sampleDate
                    ),
                    now: smokeNow
                )
            }
        }
        let sentinelVM = ProxySentinelViewModel(
            proxyHub: proxyVM,
            preferencesController: prefsController,
            enableIO: false,
            autoStartTasks: false,
            overridePersisted: smokeSentinelState,
            overrideRouteReport: smokeRouteReport
        )
        self.proxyHubViewModel = proxyVM
        self.proxySentinelViewModel = sentinelVM
        self.antigravityViewModel = agVM
        let usageVM = UsageViewModel(
            proxyHub: proxyVM,
            preferencesController: prefsController,
            enableIO: false,
            overrideSnapshot: usageSample,
            overridePricingBaseline: .remoteCached(source: .modelsDev, isStale: false),
            overridePricingRefreshedAt: usageSample.generatedAt.addingTimeInterval(-120),
            overrideReferenceDate: usageSample.generatedAt
        )
        prefsController.onUsageRefreshIntervalChanged = { [weak usageVM] interval in
            usageVM?.handleExternalRefreshIntervalChanged(interval)
        }
        self.usageViewModel = usageVM
        let logsVM = LogsViewModel(
            preferencesController: prefsController,
            enableIO: false,
            overrideSnapshot: LogsViewModel.makeSampleSnapshot(minimumLevel: .info, evictedCount: 18)
        )
        prefsController.onLogLevelChanged = { [weak logsVM] level in
            logsVM?.handleExternalLogLevelChanged(level)
        }
        self.logsViewModel = logsVM
        self.computeViewModel = ComputeViewModel(
            proxyHub: proxyVM,
            backend: PreviewComputeBackendService(simulatedDelayMs: 0),
            codingAgentManager: PreviewCodingAgentBindingManager(),
            enableIO: false,
            l10nProvider: { prefsController.l10n }
        )
        self.appUpdateViewModel = AppUpdateViewModel(
            proxyHub: proxyVM,
            preferencesController: prefsController,
            enableIO: false,
            l10nProvider: { prefsController.l10n },
            overrideVersion: "2.0.0",
            overrideBuild: "200"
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

@MainActor
private final class SmokeGeometryRecorder {
    var pageHeaderTitles: [String: CGRect] = [:]
    var antigravityHeroButton: CGRect?
    var antigravityDiagnosticsButton: CGRect?
    var settingsUpdateRow: CGRect?
    var settingsUpdateVersion: CGRect?
    var settingsUpdateAction: CGRect?
    var logsScrollToTopPill: CGRect?

    func record(_ element: SmokeLayoutElement, frame: CGRect) {
        guard frame.width > 0, frame.height > 0 else { return }
        switch element {
        case .pageHeaderTitle(let key):
            pageHeaderTitles[key] = frame
        case .antigravityHeroButton:
            antigravityHeroButton = frame
        case .antigravityDiagnosticsButton:
            antigravityDiagnosticsButton = frame
        case .settingsUpdateRow:
            settingsUpdateRow = frame
        case .settingsUpdateVersion:
            settingsUpdateVersion = frame
        case .settingsUpdateAction:
            settingsUpdateAction = frame
        case .logsScrollToTopPill:
            logsScrollToTopPill = frame
        }
    }
}

private struct GUISmokeRootView: View {
    @Bindable var state: GUISmokeState
    @Bindable var navigation: WorkspaceNavigationState
    let layoutProbe: SidebarLayoutProbe
    let smokeLayoutProbe: SmokeLayoutProbe
    @Environment(\.colorScheme) private var systemScheme
    @State private var isFullScreen = false

    var body: some View {
        let proxyVM = state.proxyHubViewModel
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
            if let agBadge = state.antigravityViewModel.sidebarBadgeTone {
                badges[.antigravity] = agBadge
            }
            if let usageBadge = state.usageViewModel.sidebarBadgeTone {
                badges[.usage] = usageBadge
            }
            if let computeBadge = state.computeViewModel.sidebarBadgeTone {
                badges[.compute] = computeBadge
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
                ProxyHubModuleView(
                    viewModel: proxyVM,
                    sentinel: state.proxySentinelViewModel,
                    l10n: l10n
                )
            case .antigravity:
                AntigravityModuleView(
                    viewModel: state.antigravityViewModel,
                    proxyHub: proxyVM,
                    l10n: l10n
                ) {
                    navigation.select(.proxy)
                }
            case .usage:
                UsageModuleView(
                    viewModel: state.usageViewModel,
                    l10n: l10n,
                    onOpenSettings: {
                        navigation.select(.settings)
                    }
                )
            case .logs:
                LogsModuleView(
                    viewModel: state.logsViewModel,
                    l10n: l10n,
                    searchFocusToken: navigation.searchFocusToken,
                    onOpenSettings: {
                        navigation.select(.settings)
                    }
                )
            case .compute:
                ComputeModuleView(
                    viewModel: state.computeViewModel,
                    l10n: l10n,
                    onOpenLogs: {
                        state.logsViewModel.selectedCategory = .compute
                        state.logsViewModel.searchQuery = ""
                        navigation.select(.logs)
                    },
                    onOpenProxySettings: {
                        navigation.select(.proxy)
                    }
                )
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
        .environment(\.smokeLayoutProbe, smokeLayoutProbe)
    }
}

@MainActor
private final class GUISmokeAppDelegate: NSObject, NSApplicationDelegate {
    private let startTime = Date()
    private let state = GUISmokeState()
    private let layoutRecorder = SidebarLayoutRecorder()
    private let smokeRecorder = SmokeGeometryRecorder()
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

    // 4 mandatory v2 geometry assertions
    private var headerTitleMinXsAt900: [String: CGFloat] = [:]
    private var headerTitleAlignmentOK = true
    private var headerTitleFailures: [String] = []

    private var antigravityZeroDisplacementOK = true
    private var antigravityDisplacementFailures: [String] = []

    private var settingsUpdateZeroJumpOK = true
    private var settingsUpdateJumpFailures: [String] = []

    private var logsScrollPinningOK = true
    private var logsScrollPinningFailures: [String] = []
    private var narrow640OverflowOK = true
    private var narrow640Audits = 0
    private var narrow640OverflowFailures: [String] = []
    private var proxyA3RightRailAlignmentOK = true
    private var proxyA3TabAudits = 0
    private var proxyA3Failures: [String] = []
    private var usageRequestsFailures: [String] = []

    private var completed = false

    // MARK: - Appearance Sync Verification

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

    // MARK: - Overlay Scroller & Collapsed Icon Rail Audits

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

    private func findLogsStreamScrollView() -> NSScrollView? {
        guard let rootView = window?.contentView else { return nil }
        return collectScrollViews(in: rootView).first {
            $0.identifier == NSUserInterfaceItemIdentifier("logs.stream.scrollView")
        }
    }

    // MARK: - Sequence Execution

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)

        let initialRect = NSRect(x: 120, y: 120, width: 900, height: 680)
        let win = NSWindow(
            contentRect: initialRect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.title = "Himalaya"
        win.minSize = NSSize(width: 640, height: 560)
        WindowChromeConfigurator.configure(window: win)

        let sidebarRec = self.layoutRecorder
        let layoutProbe = SidebarLayoutProbe { element, frame in
            sidebarRec.record(element, frame: frame)
        }
        let smokeRec = self.smokeRecorder
        let smokeProbe = SmokeLayoutProbe { element, frame in
            smokeRec.record(element, frame: frame)
        }
        let hostingView = NSHostingView(
            rootView: GUISmokeRootView(
                state: state,
                navigation: state.navigation,
                layoutProbe: layoutProbe,
                smokeLayoutProbe: smokeProbe
            )
        )
        hostingView.frame = NSRect(origin: .zero, size: initialRect.size)
        win.contentView = hostingView
        win.center()
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        win.displayIfNeeded()
        self.window = win
        self.modulesVisited.append("proxy")

        // Watchdog guarantees --gui-smoke can never hang indefinitely.
        DispatchQueue.main.asyncAfter(deadline: .now() + 35.0) { [weak self] in
            guard let self, !self.completed else { return }
            fputs("{\"guiSmoke\":\"fail\",\"failures\":[\"Timed out waiting for GUI smoke sequence\"]}\n", stderr)
            fflush(stderr)
            exit(1)
        }

        Task { @MainActor [weak self] in
            await self?.runSmokeSequence()
        }
    }

    private func settle(_ ms: Int = 180) async {
        window?.contentView?.layoutSubtreeIfNeeded()
        window?.displayIfNeeded()
        do {
            try await Task.sleep(for: .milliseconds(ms))
        } catch {
            return
        }
        window?.contentView?.layoutSubtreeIfNeeded()
        window?.displayIfNeeded()
    }

    private func resizeWindow(width: CGFloat, height: CGFloat) {
        guard let win = window else { return }
        let cur = win.frame
        let next = NSRect(x: cur.origin.x, y: cur.maxY - height, width: width, height: height)
        win.setFrame(next, display: true, animate: false)
        win.contentView?.layoutSubtreeIfNeeded()
        win.displayIfNeeded()
    }

    private func visitCompute() async {
        state.navigation.selectModule(.compute)
        modulesVisited.append("compute")
        await settle(220)
        auditOverlayScrollers(context: "compute")
        recordHeaderTitleMinX(for: .compute)
        state.computeViewModel.openConfigCenter()
        await settle(160)
        auditOverlayScrollers(context: "compute-config")
        state.computeViewModel.returnToStageFromConfigCenter()
        await settle(140)
    }

    private func runSmokeSequence() async {
        // 1. Visit all 5 modules at 900x680 (expanded sidebar): audit overlay scrollers & record Gate 1 headerTitle minX
        await settle(220)
        auditOverlayScrollers(context: "proxy")
        recordHeaderTitleMinX(for: .proxy)
        await verifyProxyA3RightRailAlignment(sizeLabel: "900x680")

        state.navigation.selectModule(.antigravity)
        modulesVisited.append("antigravity")
        await settle(220)
        auditOverlayScrollers(context: "antigravity")
        recordHeaderTitleMinX(for: .antigravity)

        // Gate 2a: Antigravity zero-displacement at 900x680
        await verifyAntigravityZeroDisplacement(sizeLabel: "900x680")

        state.navigation.selectModule(.usage)
        modulesVisited.append("usage")
        await settle(220)
        auditOverlayScrollers(context: "usage")
        recordHeaderTitleMinX(for: .usage)

        // Verify Usage Per-Request virtualized NSTableView, dynamic model filter, detail sheet & refresh interval
        await verifyUsageRequestsAndRefreshInterval()

        state.navigation.selectModule(.logs)
        modulesVisited.append("logs")
        await settle(220)
        auditOverlayScrollers(context: "logs")
        recordHeaderTitleMinX(for: .logs)

        // Gate 4: Logs scroll-pinning (> 2pt) & 24pt scroll-to-top pill
        await verifyLogsScrollPinning()

        await visitCompute()

        state.navigation.selectModule(.settings)
        modulesVisited.append("settings")
        await settle(220)
        auditOverlayScrollers(context: "settings")
        recordHeaderTitleMinX(for: .settings)

        // Gate 3: Settings update row 7-state zero-jump
        await verifySettingsUpdateSevenStateZeroJump()

        // Finalize Gate 1a: Verify all 5 header title minX values align within < 0.5pt at 900x680
        verifyFivePageHeaderAlignment(label: "900x680", valuesByKey: headerTitleMinXsAt900)

        // Gate 1b: Verify all 5 header title minX values ALSO align within < 0.5pt at wide 1200x720
        // (proving unified leading anchor between .reading 760pt pages and .workbench full-width pages)
        resizeWindow(width: 1200, height: 720)
        await settle(220)
        var wideHeaderTitleMinXs: [String: CGFloat] = [:]
        for moduleID in WorkspaceModuleID.allCases {
            state.navigation.selectModule(moduleID)
            await settle(160)
            let key = moduleID.rawValue
            if let frame = smokeRecorder.pageHeaderTitles[key] {
                wideHeaderTitleMinXs[key] = frame.minX
            } else {
                headerTitleAlignmentOK = false
                headerTitleFailures.append("[1200x720] Missing page.header.title.\(key) geometry report")
            }
        }
        verifyFivePageHeaderAlignment(label: "1200x720", valuesByKey: wideHeaderTitleMinXs)
        state.navigation.selectModule(.proxy)
        await settle(180)
        await verifyProxyA3RightRailAlignment(sizeLabel: "1200x720")
        resizeWindow(width: 900, height: 680)
        await settle(200)

        // Snapshot expanded icon centers before testing manual collapse/expand
        expandedIconMidXs = layoutRecorder.navIconFrames.mapValues(\.midX)
        state.navigation.selectModule(.proxy)
        modulesVisited.append("proxy")
        await settle(160)

        // Manual collapse & persistent collapsed icon rail audit
        state.navigation.toggleSidebar()
        manualCollapseOK = state.navigation.sidebarMachine.isCollapsed
        await settle(340)
        auditCollapsedIconRail(context: "manual-collapse")

        // Manual expand
        state.navigation.toggleSidebar()
        manualExpandOK = !state.navigation.sidebarMachine.isCollapsed
        await settle(300)

        // Resize to 640x560 (verifies hysteresis auto-collapse, collapsed icon rail & 5-module collapsed bounds)
        resizeWindow(width: 640, height: 560)
        await settle(340)
        autoCollapseAt640OK = state.navigation.sidebarMachine.isCollapsed
        auditCollapsedIconRail(context: "auto-collapse-640x560")

        for moduleID in WorkspaceModuleID.allCases {
            state.navigation.selectModule(moduleID)
            modulesVisited.append("\(moduleID.rawValue):640x560-collapsed")
            await settle(150)
            auditNarrow640ModuleBounds(
                module: moduleID,
                sidebarMode: "collapsed",
                expectedRailWidth: AppShellMetrics.collapsedRailWidth
            )
            if moduleID == .proxy {
                for section in ProxyWorkspaceSection.allCases where section != .connectivity {
                    state.proxySentinelViewModel.activeSection = section
                    await settle(150)
                    auditNarrow640ModuleBounds(
                        module: .proxy,
                        sidebarMode: "collapsed-\(section.rawValue)",
                        expectedRailWidth: AppShellMetrics.collapsedRailWidth
                    )
                }
                state.proxySentinelViewModel.activeSection = .connectivity
                await settle(120)
            }
            if moduleID == .usage {
                state.usageViewModel.selectActivityViewMode(.calendar24Weeks)
                state.usageViewModel.selectAttributionLens(.effortTiers)
                await settle(150)
                auditNarrow640ModuleBounds(
                    module: .usage,
                    sidebarMode: "collapsed-overview-calendar-effort",
                    expectedRailWidth: AppShellMetrics.collapsedRailWidth
                )
                state.usageViewModel.selectAttributionLens(.clientSurfaces)
                await settle(150)
                auditNarrow640ModuleBounds(
                    module: .usage,
                    sidebarMode: "collapsed-overview-clients",
                    expectedRailWidth: AppShellMetrics.collapsedRailWidth
                )
                state.usageViewModel.selectActivityViewMode(.weekdayHour)
                state.usageViewModel.selectAttributionLens(.workspaces)
                state.usageViewModel.selectActiveTab(.sessions)
                await settle(150)
                auditNarrow640ModuleBounds(
                    module: .usage,
                    sidebarMode: "collapsed-sessions",
                    expectedRailWidth: AppShellMetrics.collapsedRailWidth
                )
                state.usageViewModel.selectActiveTab(.requests)
                await settle(150)
                auditNarrow640ModuleBounds(
                    module: .usage,
                    sidebarMode: "collapsed-requests",
                    expectedRailWidth: AppShellMetrics.collapsedRailWidth
                )
                state.usageViewModel.selectActiveTab(.overview)
                await settle(150)
            }
            if moduleID == .antigravity {
                await verifyAntigravityZeroDisplacement(sizeLabel: "640x560")
            }
        }

        // Resize back to 900x680 (verifies lockout-free auto-expand from collapsed_auto -> expanded_auto)
        state.navigation.selectModule(.proxy)
        resizeWindow(width: 900, height: 680)
        await settle(300)
        self.autoExpandAt900OK = !state.navigation.sidebarMachine.isCollapsed

        // Narrow 640x560 with EXPANDED sidebar (208pt rail, 431pt stage): audit all 5 modules for subview overflow
        resizeWindow(width: 640, height: 560)
        await settle(260)
        if state.navigation.sidebarMachine.isCollapsed {
            state.navigation.toggleSidebar()
            await settle(280)
        }
        if state.navigation.sidebarMachine.isCollapsed {
            narrow640OverflowOK = false
            narrow640OverflowFailures.append("[640x560-expanded] Failed to expand sidebar at 640x560")
        } else {
            for moduleID in WorkspaceModuleID.allCases {
                state.navigation.selectModule(moduleID)
                modulesVisited.append("\(moduleID.rawValue):640x560-expanded")
                await settle(150)
                auditNarrow640ModuleBounds(
                    module: moduleID,
                    sidebarMode: "expanded",
                    expectedRailWidth: AppShellMetrics.expandedRailWidth
                )
                if moduleID == .proxy {
                    for section in ProxyWorkspaceSection.allCases where section != .connectivity {
                        state.proxySentinelViewModel.activeSection = section
                        await settle(150)
                        auditNarrow640ModuleBounds(
                            module: .proxy,
                            sidebarMode: "expanded-\(section.rawValue)",
                            expectedRailWidth: AppShellMetrics.expandedRailWidth
                        )
                    }
                    state.proxySentinelViewModel.activeSection = .connectivity
                    await settle(120)
                }
                if moduleID == .usage {
                    state.usageViewModel.selectActivityViewMode(.calendar24Weeks)
                    state.usageViewModel.selectAttributionLens(.effortTiers)
                    await settle(150)
                    auditNarrow640ModuleBounds(
                        module: .usage,
                        sidebarMode: "expanded-overview-calendar-effort",
                        expectedRailWidth: AppShellMetrics.expandedRailWidth
                    )
                    state.usageViewModel.selectAttributionLens(.clientSurfaces)
                    await settle(150)
                    auditNarrow640ModuleBounds(
                        module: .usage,
                        sidebarMode: "expanded-overview-clients",
                        expectedRailWidth: AppShellMetrics.expandedRailWidth
                    )
                    state.usageViewModel.selectActivityViewMode(.weekdayHour)
                    state.usageViewModel.selectAttributionLens(.workspaces)
                    state.usageViewModel.selectActiveTab(.sessions)
                    await settle(150)
                    auditNarrow640ModuleBounds(
                        module: .usage,
                        sidebarMode: "expanded-sessions",
                        expectedRailWidth: AppShellMetrics.expandedRailWidth
                    )
                    state.usageViewModel.selectActiveTab(.requests)
                    await settle(150)
                    auditNarrow640ModuleBounds(
                        module: .usage,
                        sidebarMode: "expanded-requests",
                        expectedRailWidth: AppShellMetrics.expandedRailWidth
                    )
                    state.usageViewModel.selectActiveTab(.overview)
                    await settle(150)
                }
            }
        }

        // Restore 900x680 for appearance sync checks
        state.navigation.selectModule(.proxy)
        resizeWindow(width: 900, height: 680)
        await settle(260)

        // Appearance sync transitions: .dark -> .system -> .light
        state.preferencesController.appearance = .dark
        await settle(180)
        if let win = window {
            appearanceDarkOK = win.appearance?.name == .darkAqua
            if !appearanceDarkOK {
                appearanceSyncFailures.append(
                    "Live .dark transition expected window.appearance?.name == .darkAqua, got \(String(describing: win.appearance?.name))"
                )
            }
        }

        state.preferencesController.appearance = .system
        await settle(180)
        if let win = window {
            appearanceSystemOK = win.appearance == nil
            if !appearanceSystemOK {
                appearanceSyncFailures.append(
                    "Live .dark -> .system transition expected window.appearance == nil, got \(String(describing: win.appearance?.name))"
                )
            }
        }

        state.preferencesController.appearance = .light
        await settle(180)

        await captureProxyA3VisualSnapshots()

        finishAndExit()
    }

    // MARK: - 4 Mandatory Runtime Geometry Gates

    private func recordHeaderTitleMinX(for module: WorkspaceModuleID) {
        let key = module.rawValue
        if let frame = smokeRecorder.pageHeaderTitles[key] {
            headerTitleMinXsAt900[key] = frame.minX
        } else {
            headerTitleAlignmentOK = false
            headerTitleFailures.append("Missing page.header.title.\(key) geometry report")
        }
    }

    private func verifyUsageRequestsAndRefreshInterval() async {
        let usageVM = state.usageViewModel
        let prefs = state.preferencesController

        // 1. Switch to Per-Request tab (Option A: AppKit NSTableView inside .fillViewport)
        usageVM.selectActiveTab(.requests)
        await settle(220)
        auditOverlayScrollers(context: "usage-requests")

        if let contentView = window?.contentView {
            let reqScrollViews = collectScrollViews(in: contentView).compactMap { $0 as? UsageRequestScrollView }
            if reqScrollViews.isEmpty {
                usageRequestsFailures.append("Usage Requests tab did not mount UsageRequestScrollView")
            } else {
                for sv in reqScrollViews where sv.hasHorizontalScroller {
                    usageRequestsFailures.append("UsageRequestScrollView unexpectedly enabled horizontal scrolling")
                }
            }
        }

        if usageVM.filteredRequests.isEmpty {
            usageRequestsFailures.append("Usage Requests tab rendered 0 rows for smokeSample")
        }
        if usageVM.availableRequestModels.isEmpty {
            usageRequestsFailures.append("Usage dynamic model filter options unexpectedly empty for smokeSample")
        }

        // 2. Verify model drill-down & filter reset
        if let firstModel = usageVM.availableRequestModels.first {
            usageVM.inspectRequests(forModelFamilyID: firstModel.canonicalFamilyID)
            await settle(120)
            let mismatch = usageVM.filteredRequests.contains { $0.canonicalFamilyID != firstModel.canonicalFamilyID }
            if usageVM.filteredRequests.isEmpty || mismatch {
                usageRequestsFailures.append("Usage model drill-down filter failed for \(firstModel.canonicalFamilyID)")
            }
            usageVM.resetRequestFilters()
            await settle(120)
        }

        // 3. Verify In-Page Request Detail push & pop cleanly without modal sheet or crash
        if let firstReq = usageVM.filteredRequests.first {
            usageVM.inspectRequest(firstReq.turnKey)
            await settle(180)
            if usageVM.inspectedRequest?.turnKey != firstReq.turnKey {
                usageRequestsFailures.append("Usage In-Page Request Detail failed to resolve inspectedRequest")
            }
            if usageVM.detailRoute.returnTab != .requests {
                usageRequestsFailures.append("Usage In-Page Request Detail did not preserve returnTab == .requests")
            }
            usageVM.dismissRequestDetail()
            await settle(160)
            if !usageVM.detailRoute.isRoot || usageVM.activeTab != .requests {
                usageRequestsFailures.append("Usage In-Page Request Detail pop did not restore .root / .requests")
            }
        }

        // 4. Verify pure-Swift zero-ObjC formatters & local POSIX row-time parity
        let formatterChecks: [(String, String, String)] = [
            ("compactTokens(999)", UsageViewModel.formatCompactTokens(999), "999"),
            ("compactTokens(12_340)", UsageViewModel.formatCompactTokens(12_340), "12.3K"),
            ("compactTokens(250_000)", UsageViewModel.formatCompactTokens(250_000), "250K"),
            ("compactTokens(4_567_890)", UsageViewModel.formatCompactTokens(4_567_890), "4.57M"),
            ("compactTokens(123_456_789)", UsageViewModel.formatCompactTokens(123_456_789), "123.5M"),
            ("compactTokens(2_345_678_901)", UsageViewModel.formatCompactTokens(2_345_678_901), "2.35B"),
            ("cacheHit(0.875)", UsageViewModel.formatCacheHitRate(0.875), "87.5%"),
            ("speedNumber(142.36)", UsageViewModel.formatSpeedNumber(142.36), "142.4"),
            ("speedWithUnit(98.74)", UsageViewModel.formatSpeedWithUnit(98.74), "98.7 tok/s"),
            ("latencyMs(845)", UsageViewModel.formatLatencyMs(845), "845ms"),
            ("latencyMs(1_234)", UsageViewModel.formatLatencyMs(1_234), "1.23s"),
            ("ratePerMillion(0)", UsageViewModel.formatRatePerMillion(0), "$0"),
            ("ratePerMillion(0.05)", UsageViewModel.formatRatePerMillion(Decimal(string: "0.05")!), "$0.05"),
            ("ratePerMillion(0.075)", UsageViewModel.formatRatePerMillion(Decimal(string: "0.075")!), "$0.075"),
            ("ratePerMillion(0.10)", UsageViewModel.formatRatePerMillion(Decimal(string: "0.10")!), "$0.10"),
            ("ratePerMillion(3)", UsageViewModel.formatRatePerMillion(Decimal(3)), "$3.00"),
            ("ratePerMillion(15.5)", UsageViewModel.formatRatePerMillion(Decimal(string: "15.5")!), "$15.50"),
            ("ratePerMillion(1000)", UsageViewModel.formatRatePerMillion(Decimal(1000)), "$1000.00"),
            ("ratePerMillion(nan)", UsageViewModel.formatRatePerMillion(.nan), "—")
        ]
        for (label, actual, expected) in formatterChecks where actual != expected {
            usageRequestsFailures.append("Usage formatter mismatch for \(label): got '\(actual)', expected '\(expected)'")
        }
        let refNow = Date(timeIntervalSince1970: 1_796_200_000)
        let localRef = UsageViewModel.localYearAndDay(for: refNow)
        for delta: TimeInterval in [-300, -7_200, -90_000, -400_000] {
            let sampleDate = refNow.addingTimeInterval(delta)
            let fastText = UsageViewModel.formatLocalRequestRowTime(
                sampleDate,
                referenceYear: localRef.year,
                referenceYearDay: localRef.yearDay
            )
            let calText = UsageViewModel.formatRequestRowTime(sampleDate, referenceDate: refNow)
            if fastText != calText {
                usageRequestsFailures.append("Usage local row time mismatch (delta=\(delta)): fast='\(fastText)' vs cal='\(calText)'")
            }
        }
        // Verify non-finite and extreme dates never trap in POSIX row-time helpers
        for extremeDate in [Date(timeIntervalSince1970: .nan), Date.distantPast, Date.distantFuture] {
            _ = UsageViewModel.localYearAndDay(for: extremeDate)
            let text = UsageViewModel.formatLocalRequestRowTime(
                extremeDate,
                referenceYear: localRef.year,
                referenceYearDay: localRef.yearDay
            )
            if extremeDate.timeIntervalSince1970.isNaN && text != "—" {
                usageRequestsFailures.append("Usage formatLocalRequestRowTime(NaN) returned '\(text)', expected '—'")
            }
        }

        // 5. Verify instant time-range switching keeps heroMetrics & hasRequestsInWindow synchronized
        let initialRange = usageVM.selectedTimeRange
        for targetRange in [UsageTimeRange.day24h, .days7, .days30, .all, initialRange] {
            usageVM.selectedTimeRange = targetRange
            if usageVM.heroMetrics != UsageHeroMetricSnapshot(from: usageVM.snapshot) {
                usageRequestsFailures.append("Usage heroMetrics diverged from snapshot after switching to \(targetRange.rawValue)")
            }
            if usageVM.hasRequestsInWindow != !usageVM.snapshot.requests.isEmpty {
                usageRequestsFailures.append("Usage hasRequestsInWindow diverged from snapshot after switching to \(targetRange.rawValue)")
            }
        }

        // 5b. Scale stress test on isolated UsageViewModel (10,000 turns ingested 120s ago — 4x past old 30s cliff!)
        verifyUsageViewModelTenThousandTurnSwitching(l10n: prefs.l10n)

        // 5c. Live async (`enableIO: true`) concurrency, 24H empty/drift, deferred tab handoff & race checks
        await verifyUsageViewModelLiveAsyncConcurrencyAnd24HEdgeCases()

        // 6. Verify refresh interval selection syncs bidirectionally with AppPreferencesController (Settings <-> Usage)
        let originalInterval = prefs.usageRefreshInterval
        prefs.usageRefreshInterval = .seconds10
        if usageVM.refreshInterval != .seconds10 {
            usageRequestsFailures.append("Settings usageRefreshInterval did not sync to UsageViewModel")
        }
        prefs.usageRefreshInterval = .off
        if usageVM.refreshInterval != .off {
            usageRequestsFailures.append("Settings usageRefreshInterval .off did not sync to UsageViewModel")
        }
        usageVM.selectRefreshInterval(.seconds30)
        if prefs.usageRefreshInterval != .seconds30 {
            usageRequestsFailures.append("UsageViewModel selectRefreshInterval did not sync to AppPreferencesController")
        }
        prefs.usageRefreshInterval = originalInterval

        // 7. Verify Settings logLevel syncs cleanly to LogsViewModel
        let originalLogLevel = prefs.logLevel
        prefs.logLevel = .warning
        if state.logsViewModel.snapshot.minimumLevel != .warning {
            usageRequestsFailures.append("Settings logLevel did not sync to LogsViewModel")
        }
        prefs.logLevel = originalLogLevel

        // Verify Overview Cost Anatomy & Attribution Top Driver snapshots
        let overviewAnatomy = usageVM.overviewCostAnatomySnapshot(l10n: prefs.l10n)
        if overviewAnatomy.buckets.count != 4 || overviewAnatomy.totalTokens <= 0 {
            usageRequestsFailures.append("Usage Overview Cost Anatomy expected 4 non-empty buckets for smokeSample")
        }
        if usageVM.attributionTopDriverSnapshot(l10n: prefs.l10n) == nil {
            usageRequestsFailures.append("Usage Attribution Top Driver snapshot unexpectedly nil for smokeSample")
        }

        // Verify Sessions tab + In-Page Session Detail push, actor filter, inline top-step expand & pop cleanly on smokeSample
        usageVM.selectActiveTab(.sessions)
        await settle(160)
        if usageVM.filteredAndSortedSessions().isEmpty {
            usageRequestsFailures.append("Usage Sessions tab rendered 0 sessions for smokeSample")
        } else if let firstSession = usageVM.filteredAndSortedSessions().first {
            usageVM.inspectSession(firstSession.rootConversationID)
            await settle(180)
            if usageVM.inspectedSession?.rootConversationID != firstSession.rootConversationID {
                usageRequestsFailures.append("Usage In-Page Session Detail failed to resolve inspectedSession")
            }
            if let detailSnap = usageVM.sessionDetailViewSnapshot(l10n: prefs.l10n) {
                if detailSnap.kpiItems.count != 6 {
                    usageRequestsFailures.append("Usage In-Page Session Detail expected 6 KPI items, got \(detailSnap.kpiItems.count)")
                }
                if let firstStep = detailSnap.topSteps.first {
                    usageVM.toggleDetailExpandedStep(firstStep.id)
                    if usageVM.detailRoute.expandedStepID != firstStep.id {
                        usageRequestsFailures.append("Usage In-Page Session Detail failed to expand top step inline")
                    }
                    usageVM.toggleDetailExpandedStep(firstStep.id)
                    if usageVM.detailRoute.expandedStepID != nil {
                        usageRequestsFailures.append("Usage In-Page Session Detail failed to collapse expanded top step")
                    }
                }
                if let firstSub = detailSnap.subagentRows.first {
                    usageVM.selectDetailActorFilter(firstSub.conversationID)
                    if usageVM.detailRoute.selectedActorID != firstSub.conversationID {
                        usageRequestsFailures.append("Usage In-Page Session Detail failed to select actor filter")
                    }
                    usageVM.selectDetailActorFilter(nil)
                }
            } else {
                usageRequestsFailures.append("Usage In-Page Session Detail failed to build sessionDetailViewSnapshot")
            }
            usageVM.popDetail()
            await settle(140)
            if !usageVM.detailRoute.isRoot || usageVM.activeTab != .sessions {
                usageRequestsFailures.append("Usage In-Page Session Detail pop did not restore .root / .sessions")
            }
        }

        // Restore Overview tab for clean baseline
        usageVM.selectActiveTab(.overview)
        await settle(150)
    }

    private func verifyUsageViewModelTenThousandTurnSwitching(l10n: L10n) {
        let now = Date()
        let collectedAt = now.addingTimeInterval(-120) // 120s ago (4x past old 30s wall-clock cliff)
        let models: [(String, String)] = [
            ("gemini-4-neon-xhigh", "Gemini 4 Neon (XHigh)"),
            ("claude-opus-4-6-thinking", "Claude Opus 4.6 (Thinking)"),
            ("gemini-4-argon-high", "Gemini 4 Argon (High)"),
            ("claude-sonnet-4-6", "Claude Sonnet 4.6"),
            ("gemini-4-hydrogen-tiered-high", "Gemini 4 Hydrogen (High)")
        ]

        var turns: [RawUsageTurn] = []
        turns.reserveCapacity(10_000)

        // 2,000 turns inside 12h (24H / 7D / 30D / All)
        for i in 0..<2_000 {
            let m = models[i % models.count]
            turns.append(
                RawUsageTurn(
                    conversationID: "smoke-24h-\(i / 20)",
                    stepIndex: (i % 20) + 1,
                    timestamp: now.addingTimeInterval(-Double(60 + (i % 40_000))),
                    rawModelID: m.0,
                    displayLabel: m.1,
                    inputTokens: Int64(2_000 + (i % 10_000)),
                    outputTokens: Int64(400 + (i % 1_500)),
                    cacheReadTokens: Int64(20_000 + (i % 80_000)),
                    ttftMs: Int64(500 + (i % 1_200)),
                    streamingMs: Int64(2_500 + (i % 10_000)),
                    hasNativeTiming: true,
                    hasExplicitCacheFields: true,
                    source: .sqliteProtobuf
                )
            )
        }
        // 1 boundary-drift turn: inside 24H at collectedAt (-24h + 15s), aged OUT of 24H at live `now` (-24h - 105s)
        turns.append(
            RawUsageTurn(
                conversationID: "smoke-boundary-drift",
                stepIndex: 1,
                timestamp: collectedAt.addingTimeInterval(-86_400 + 15),
                rawModelID: models[0].0,
                displayLabel: models[0].1,
                inputTokens: 5_000,
                outputTokens: 600,
                cacheReadTokens: 15_000,
                ttftMs: 700,
                streamingMs: 3_000,
                hasNativeTiming: true,
                hasExplicitCacheFields: true,
                source: .sqliteProtobuf
            )
        )
        // 3,000 turns between 2d and 5d ago (7D / 30D / All)
        for i in 0..<3_000 {
            let m = models[i % models.count]
            turns.append(
                RawUsageTurn(
                    conversationID: "smoke-7d-\(i / 20)",
                    stepIndex: (i % 20) + 1,
                    timestamp: now.addingTimeInterval(-Double(2 * 86_400 + (i * 80))),
                    rawModelID: m.0,
                    displayLabel: m.1,
                    inputTokens: Int64(3_000 + (i % 12_000)),
                    outputTokens: Int64(350 + (i % 1_600)),
                    cacheReadTokens: Int64(25_000 + (i % 90_000)),
                    ttftMs: Int64(600 + (i % 1_400)),
                    streamingMs: Int64(2_000 + (i % 12_000)),
                    hasNativeTiming: true,
                    hasExplicitCacheFields: true,
                    source: .sqliteProtobuf
                )
            )
        }
        // 3,000 turns between 10d and 25d ago (30D / All)
        for i in 0..<3_000 {
            let m = models[i % models.count]
            turns.append(
                RawUsageTurn(
                    conversationID: "smoke-30d-\(i / 20)",
                    stepIndex: (i % 20) + 1,
                    timestamp: now.addingTimeInterval(-Double(10 * 86_400 + (i * 400))),
                    rawModelID: m.0,
                    displayLabel: m.1,
                    inputTokens: Int64(4_000 + (i % 15_000)),
                    outputTokens: Int64(500 + (i % 2_000)),
                    cacheReadTokens: Int64(30_000 + (i % 100_000)),
                    ttftMs: Int64(700 + (i % 1_600)),
                    streamingMs: Int64(3_000 + (i % 15_000)),
                    hasNativeTiming: true,
                    hasExplicitCacheFields: true,
                    source: .sqliteProtobuf
                )
            )
        }
        // 1,999 turns between 40d and 60d ago (All only)
        for i in 0..<1_999 {
            let m = models[i % models.count]
            turns.append(
                RawUsageTurn(
                    conversationID: "smoke-all-\(i / 20)",
                    stepIndex: (i % 20) + 1,
                    timestamp: now.addingTimeInterval(-Double(40 * 86_400 + (i * 800))),
                    rawModelID: m.0,
                    displayLabel: m.1,
                    inputTokens: Int64(1_500 + (i % 8_000)),
                    outputTokens: Int64(250 + (i % 1_000)),
                    cacheReadTokens: Int64(10_000 + (i % 60_000)),
                    ttftMs: Int64(400 + (i % 1_000)),
                    streamingMs: Int64(1_800 + (i % 9_000)),
                    hasNativeTiming: true,
                    hasExplicitCacheFields: true,
                    source: .sqliteProtobuf
                )
            )
        }

        let stressVM = UsageViewModel(enableIO: false)
        stressVM.loadSyntheticTurnsForSmoke(turns, collectedAt: collectedAt)

        // 1. Even 120s after `collectedAt`, 7D / 30D / All have identical boundary counts and MUST commit synchronously
        stressVM.selectedTimeRange = .days30
        if stressVM.snapshot.totalRequests != 8_001 {
            usageRequestsFailures.append("StressVM 30D expected 8001 requests, got \(stressVM.snapshot.totalRequests)")
        }
        stressVM.selectedTimeRange = .days7
        if stressVM.snapshot.totalRequests != 5_001 {
            usageRequestsFailures.append("StressVM 7D expected 5001 requests, got \(stressVM.snapshot.totalRequests)")
        }
        stressVM.selectedTimeRange = .all
        if stressVM.snapshot.totalRequests != 10_000 {
            usageRequestsFailures.append("StressVM All expected 10000 requests, got \(stressVM.snapshot.totalRequests)")
        }

        // 2. Switching to 24H detects the 1 aged-out boundary turn and reslices to exact 2,000
        stressVM.selectedTimeRange = .day24h
        if stressVM.snapshot.totalRequests != 2_000 {
            usageRequestsFailures.append("StressVM 24H expected 2000 after boundary drift, got \(stressVM.snapshot.totalRequests)")
        }

        // 3. 40 rapid switches across all 4 ranges + rowSnapshots(l10n:) MUST hit O(1) caches under 50ms total
        let clock = ContinuousClock()
        var rowChecksum = 0
        let rapidSwitchElapsed = clock.measure {
            let cycle: [UsageTimeRange] = [.days7, .days30, .day24h, .all]
            for i in 0..<40 {
                stressVM.selectedTimeRange = cycle[i % cycle.count]
                let rows = stressVM.rowSnapshots(l10n: l10n)
                rowChecksum &+= rows.count
            }
        }
        if rowChecksum <= 0 {
            usageRequestsFailures.append("StressVM rowSnapshots returned 0 rows across 40 switches")
        }
        if rapidSwitchElapsed >= .milliseconds(50) {
            usageRequestsFailures.append("StressVM 40 rapid 10k range switches + rowSnapshots took \(rapidSwitchElapsed) (>= 50ms)")
        }

        // 4. Non-default costDescending sort across ALL 4 ranges (24H/7D/30D/All) warms & hits requestQueryCache
        stressVM.selectRequestSortKey(.costDescending)
        stressVM.selectedTimeRange = .day24h
        if stressVM.filteredRequests.count != 2_000 {
            usageRequestsFailures.append("StressVM costDescending 24H expected 2000 rows, got \(stressVM.filteredRequests.count)")
        }
        stressVM.selectedTimeRange = .days7
        stressVM.selectedTimeRange = .days30
        stressVM.selectedTimeRange = .all
        stressVM.selectedTimeRange = .days30
        if stressVM.filteredRequests.count != 8_001 {
            usageRequestsFailures.append("StressVM costDescending 30D expected 8001 rows, got \(stressVM.filteredRequests.count)")
        }
        if let firstCost = stressVM.filteredRequests.first?.totalCostUSD,
           let lastCost = stressVM.filteredRequests.last?.totalCostUSD,
           firstCost < lastCost {
            usageRequestsFailures.append("StressVM costDescending order violated: first=\(firstCost) < last=\(lastCost)")
        }
        let cachedSortSwitchElapsed = clock.measure {
            let cycle: [UsageTimeRange] = [.day24h, .days7, .days30, .all]
            for i in 0..<40 {
                stressVM.selectedTimeRange = cycle[i % cycle.count]
            }
        }
        if cachedSortSwitchElapsed >= .milliseconds(25) {
            usageRequestsFailures.append("StressVM 40 cached costDescending 24H/7D/30D/All switches took \(cachedSortSwitchElapsed) (>= 25ms)")
        }

        // 5. Verify O(1) fastRowIndexInFilteredRequests across all 4 ranges on default .timeDescending
        stressVM.selectRequestSortKey(.timeDescending)
        for range in [UsageTimeRange.day24h, .days7, .days30, .all] {
            stressVM.selectedTimeRange = range
            if let firstRec = stressVM.filteredRequests.first,
               stressVM.fastRowIndexInFilteredRequests(for: firstRec.turnKey) != 0 {
                usageRequestsFailures.append("StressVM fastRowIndexInFilteredRequests failed for first row in \(range.rawValue)")
            }
            if let lastRec = stressVM.filteredRequests.last,
               stressVM.fastRowIndexInFilteredRequests(for: lastRec.turnKey) != stressVM.filteredRequests.count - 1 {
                usageRequestsFailures.append("StressVM fastRowIndexInFilteredRequests failed for last row in \(range.rawValue)")
            }
        }
    }

    private func waitForUsageAsyncWork(_ vm: UsageViewModel, timeoutMs: Int = 4_000) async -> Bool {
        let deadline = ContinuousClock.now + .milliseconds(timeoutMs)
        while vm.hasPendingAsyncWorkForSmoke {
            if ContinuousClock.now >= deadline {
                return false
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return true
    }

    private func verifyUsageViewModelLiveAsyncConcurrencyAnd24HEdgeCases() async {
        // Isolated `enableIO: true` VM with empty roots & nil disk caches (100% host-safe, exercises real async paths).
        let liveVM = UsageViewModel(
            enableIO: true,
            collector: AntigravityUsageCollector(roots: [], cacheFileURL: nil),
            pricingService: ModelPricingService(cacheDirectory: nil)
        )

        let now = Date()
        let collectedAt = now.addingTimeInterval(-120)
        let models: [(String, String)] = [
            ("gemini-4-neon-xhigh", "Gemini 4 Neon (XHigh)"),
            ("claude-opus-4-6-thinking", "Claude Opus 4.6 (Thinking)"),
            ("gemini-4-argon-high", "Gemini 4 Argon (High)")
        ]

        // Build 6,502 turns:
        // - 2,500 turns inside 24H (>= backgroundResliceThreshold = 2,000)
        // - 2 turns that were inside 24H at `collectedAt` (-24h + 20s) and aged OUT of 24H by live `now`
        // - 4,000 turns between 2d and 5d ago (7D / 30D / All; includes untimed JSONL rows)
        var turns: [RawUsageTurn] = []
        turns.reserveCapacity(6_502)
        for i in 0..<2_500 {
            let m = models[i % models.count]
            let isUntimed = (i % 10 == 0)
            turns.append(
                RawUsageTurn(
                    conversationID: "live-24h-\(i / 25)",
                    stepIndex: (i % 25) + 1,
                    timestamp: now.addingTimeInterval(-Double(60 + (i * 15))),
                    rawModelID: m.0,
                    displayLabel: m.1,
                    inputTokens: Int64(2_000 + (i % 8_000)),
                    outputTokens: Int64(300 + (i % 1_200)),
                    cacheReadTokens: Int64(15_000 + (i % 40_000)),
                    ttftMs: isUntimed ? nil : Int64(400 + (i % 900)),
                    streamingMs: isUntimed ? nil : Int64(2_000 + (i % 8_000)),
                    hasNativeTiming: !isUntimed,
                    hasExplicitCacheFields: true,
                    source: isUntimed ? .transcriptJSONL : .sqliteProtobuf
                )
            )
        }
        for i in 0..<2 {
            turns.append(
                RawUsageTurn(
                    conversationID: "live-drift-24h",
                    stepIndex: i + 1,
                    timestamp: collectedAt.addingTimeInterval(-86_400 + Double((i + 1) * 20)),
                    rawModelID: models[0].0,
                    displayLabel: models[0].1,
                    inputTokens: 3_000,
                    outputTokens: 500,
                    cacheReadTokens: 10_000,
                    ttftMs: 600,
                    streamingMs: 3_000,
                    hasNativeTiming: true,
                    hasExplicitCacheFields: true,
                    source: .sqliteProtobuf
                )
            )
        }
        for i in 0..<4_000 {
            let m = models[i % models.count]
            let isUntimed = (i % 8 == 0)
            turns.append(
                RawUsageTurn(
                    conversationID: "live-7d-\(i / 25)",
                    stepIndex: (i % 25) + 1,
                    timestamp: now.addingTimeInterval(-Double(2 * 86_400 + (i * 50))),
                    rawModelID: m.0,
                    displayLabel: m.1,
                    inputTokens: Int64(3_000 + (i % 10_000)),
                    outputTokens: Int64(400 + (i % 1_500)),
                    cacheReadTokens: Int64(20_000 + (i % 50_000)),
                    ttftMs: isUntimed ? nil : Int64(500 + (i % 1_000)),
                    streamingMs: isUntimed ? nil : Int64(2_500 + (i % 10_000)),
                    hasNativeTiming: !isUntimed,
                    hasExplicitCacheFields: true,
                    source: isUntimed ? .transcriptJSONL : .sqliteProtobuf
                )
            )
        }

        // 1. Initial async batch build (`enableIO == true`, turns >= 500) + Refresh Livelock Regression Gate:
        //    An overlapping 100% cache-hit auto-refresh arriving while the full index rebuild is STILL in flight
        //    MUST NOT cancel or restart the rebuild (`aggregationGenerationForSmoke` stays identical!).
        liveVM.loadSyntheticTurnsForSmoke(turns, collectedAt: collectedAt)
        let genDuringRebuild = liveVM.aggregationGenerationForSmoke
        if liveVM.hasPendingAsyncWorkForSmoke {
            liveVM.simulateCacheHitAutoRefreshForSmoke(collectedAt: collectedAt.addingTimeInterval(5))
            if liveVM.aggregationGenerationForSmoke != genDuringRebuild {
                usageRequestsFailures.append("LiveAsync cache-hit scan during in-flight rebuild cancelled and restarted aggregation (gen \(genDuringRebuild)->\(liveVM.aggregationGenerationForSmoke))")
            }
        }
        if !(await waitForUsageAsyncWork(liveVM)) {
            usageRequestsFailures.append("LiveAsync initial 6502-turn build timed out")
            return
        }
        if liveVM.snapshot.totalRequests != 6_502 {
            usageRequestsFailures.append("LiveAsync initial 7D expected 6502 requests, got \(liveVM.snapshot.totalRequests)")
        }

        // Verify CC Switch presets (.today, .days14) and CC Switch formatters cleanly
        liveVM.selectRangePreset(.today)
        if liveVM.selectedRangePreset != .today || liveVM.snapshot.requests.count > 2_500 {
            usageRequestsFailures.append("LiveAsync .today preset invalid: count=\(liveVM.snapshot.requests.count)")
        }
        liveVM.selectRangePreset(.days14)
        if liveVM.selectedRangePreset != .days14 || liveVM.snapshot.requests.count != 6_502 {
            usageRequestsFailures.append("LiveAsync .days14 preset expected 6502, got \(liveVM.snapshot.requests.count)")
        }
        liveVM.selectRangePreset(.days7)
        let ccFormatterChecks: [(String, String, String)] = [
            ("ccTokens(2_805)", UsageViewModel.formatCCSwitchTokens(2_805), "2,805"),
            ("ccTokens(153_200)", UsageViewModel.formatCCSwitchTokens(153_200), "153K"),
            ("ccTokens(112_400_000)", UsageViewModel.formatCCSwitchTokens(112_400_000), "112M"),
            ("ccHitRate(0.9824)", UsageViewModel.formatCCSwitchHitRate(0.9824), "98.2%"),
            ("ccHitRate(0.9997)", UsageViewModel.formatCCSwitchHitRate(0.9997), "100%"),
            ("ccEstSpeed(59.6)", UsageViewModel.formatCCSwitchEstimatedSpeed(59.6), "≈60 tok/s"),
            ("ccSeconds(8_500)", UsageViewModel.formatCCSwitchSeconds(8_500), "≈8.5s"),
            ("ccSeconds(30_400)", UsageViewModel.formatCCSwitchSeconds(30_400), "≈30.4s"),
            ("exactSeconds(8_500)", UsageViewModel.formatExactSeconds(8_500), "8.5s"),
            ("exactSpeed(145.4)", UsageViewModel.formatExactSpeedInteger(145.4), "145 tok/s"),
            ("exactSpeedOverflow(1e20)", UsageViewModel.formatExactSpeedInteger(1e20), "—"),
            ("exactSpeedTiny(0.01)", UsageViewModel.formatExactSpeedInteger(0.01), "<0.1 tok/s"),
            ("bufferedE2E(28.6)", UsageViewModel.formatBufferedE2ESpeed(28.6), "29/s E2E"),
            ("bufferedE2EZH(28.6)", UsageViewModel.formatBufferedE2ESpeed(28.6, suffix: "含首字"), "29/s 含首字"),
            ("bufferedE2EOverflow(1e20)", UsageViewModel.formatBufferedE2ESpeed(1e20), "—")
        ]
        for (label, actual, expected) in ccFormatterChecks where actual != expected {
            usageRequestsFailures.append("CC Switch formatter mismatch for \(label): got '\(actual)', expected '\(expected)'")
        }

        // 2. Race test: click drifted 24H (triggers async reslice >= 2,000), immediately click unchanged 30D;
        //    30D commits synchronously, background 24H finishes warming cache WITHOUT double-committing 30D!
        liveVM.selectedTimeRange = .day24h
        liveVM.selectedTimeRange = .days30
        let revAfterSync30D = liveVM.rowDataRevision
        let reqRevAfterSync30D = liveVM.requestDataRevision
        if liveVM.snapshot.timeRange != .days30 || liveVM.snapshot.totalRequests != 6_502 {
            usageRequestsFailures.append("LiveAsync rapid 24H->30D did not synchronously commit 30D")
        }
        if !(await waitForUsageAsyncWork(liveVM)) {
            usageRequestsFailures.append("LiveAsync background 24H reslice timed out")
            return
        }
        if liveVM.snapshot.timeRange != .days30 {
            usageRequestsFailures.append("LiveAsync background 24H reslice clobbered active 30D range with \(liveVM.snapshot.timeRange.rawValue)")
        }
        if liveVM.rowDataRevision != revAfterSync30D || liveVM.requestDataRevision != reqRevAfterSync30D {
            usageRequestsFailures.append("LiveAsync background 24H reslice redundantly double-committed 30D (rowRev \(revAfterSync30D)->\(liveVM.rowDataRevision), reqRev \(reqRevAfterSync30D)->\(liveVM.requestDataRevision))")
        }
        // Subsequent click back to 24H MUST hit the freshly warmed exact 2,500 snapshot synchronously!
        liveVM.selectedTimeRange = .day24h
        if liveVM.snapshot.timeRange != .day24h || liveVM.snapshot.totalRequests != 2_500 {
            usageRequestsFailures.append("LiveAsync warmed 24H expected 2500 requests synchronously, got \(liveVM.snapshot.totalRequests)")
        }

        // 3. Deferred Overview->Requests handoff & non-empty async filtering state:
        //    Switch to Overview tab, enable costDescending, switch to 7D (deferred), then open Requests tab.
        liveVM.selectActiveTab(.overview)
        liveVM.selectRequestSortKey(.costDescending)
        liveVM.selectedTimeRange = .days7
        if case .deferred = liveVM.requestQueryState {
            // expected
        } else {
            usageRequestsFailures.append("LiveAsync expected .deferred on Overview tab with uncached costDescending, got \(liveVM.requestQueryState)")
        }
        liveVM.selectActiveTab(.requests)
        // Immediately after switching to Requests tab on 6,502 rows, either filtering is in flight (clearing stale 24H rows) or already completed.
        if liveVM.requestQueryState.isFiltering && !liveVM.filteredRequests.isEmpty {
            usageRequestsFailures.append("LiveAsync stale 24H rows remained visible while deferred 7D async filter started")
        }
        if !(await waitForUsageAsyncWork(liveVM)) {
            usageRequestsFailures.append("LiveAsync deferred 7D costDescending sort timed out")
            return
        }
        if liveVM.requestQueryState != .synchronized || liveVM.filteredRequests.count != 6_502 {
            usageRequestsFailures.append("LiveAsync deferred 7D costDescending final state invalid: state=\(liveVM.requestQueryState), count=\(liveVM.filteredRequests.count)")
        }

        // 4. Stale requestFilterTask overwrite race: trigger async tokensDescending sort on 6,502 rows,
        //    immediately revert to default .timeDescending (Fast Path 1); cancelled async task MUST NOT overwrite!
        liveVM.selectRequestSortKey(.tokensDescending)
        liveVM.selectRequestSortKey(.timeDescending)
        try? await Task.sleep(for: .milliseconds(60))
        if !(await waitForUsageAsyncWork(liveVM)) {
            usageRequestsFailures.append("LiveAsync filter race drain timed out")
            return
        }
        if liveVM.requestSortKey != .timeDescending || liveVM.filteredRequests.first?.turnKey != liveVM.snapshot.requests.first?.turnKey {
            usageRequestsFailures.append("LiveAsync cancelled tokensDescending task overwrote fast-path .timeDescending filteredRequests")
        }

        // 5. O(1) reconcileRequestSelections clears selectedRequestKey when excluded by timedOnly filter
        if let untimed = liveVM.filteredRequests.first(where: { $0.primaryTokensPerSecond == nil }) {
            liveVM.selectRequestRow(untimed.turnKey)
            liveVM.toggleTimedOnlyFilter()
            if liveVM.selectedRequestKey != nil {
                usageRequestsFailures.append("LiveAsync reconcileRequestSelections did not clear untimed selectedRequestKey under timedOnly")
            }
            if !(await waitForUsageAsyncWork(liveVM)) {
                usageRequestsFailures.append("LiveAsync timedOnly filter timed out")
                return
            }
            liveVM.toggleTimedOnlyFilter()
        }

        // 6. inspectRequests(forModelFamilyID:) from Overview tab bumps requestScrollToTopToken exactly ONCE
        liveVM.selectActiveTab(.overview)
        let scrollBeforeDrillDown = liveVM.requestScrollToTopToken
        liveVM.inspectRequests(forModelFamilyID: "claude-opus-4-6")
        if !(await waitForUsageAsyncWork(liveVM)) {
            usageRequestsFailures.append("LiveAsync inspectRequests drill-down timed out")
            return
        }
        if liveVM.activeTab != .requests || liveVM.selectedRequestModelFilter != "claude-opus-4-6" {
            usageRequestsFailures.append("LiveAsync inspectRequests failed to switch tab or set filter")
        }
        if liveVM.requestScrollToTopToken != scrollBeforeDrillDown + 1 {
            usageRequestsFailures.append("LiveAsync inspectRequests bumped scrollToTopToken \(liveVM.requestScrollToTopToken - scrollBeforeDrillDown) times (expected 1)")
        }

        // 7. Empty 24H window on Overview tab with active filter MUST clear filteredRequests immediately (zero stale retention!)
        let historicalOnlyTurns = turns.filter { ($0.timestamp ?? now) < now.addingTimeInterval(-36 * 3_600) }
        liveVM.selectActiveTab(.overview)
        liveVM.selectRequestSortKey(.costDescending)
        liveVM.loadSyntheticTurnsForSmoke(historicalOnlyTurns, collectedAt: now)
        if !(await waitForUsageAsyncWork(liveVM)) {
            usageRequestsFailures.append("LiveAsync historical-only build timed out")
            return
        }
        liveVM.selectedTimeRange = .day24h
        if !liveVM.filteredRequests.isEmpty || liveVM.requestQueryState != .synchronized {
            usageRequestsFailures.append("LiveAsync empty 24H on Models tab retained \(liveVM.filteredRequests.count) stale rows (state=\(liveVM.requestQueryState))")
        }

        // 8. Cache-hit auto-refresh offloads inactive drift off @MainActor without blocking or crashing
        liveVM.selectedTimeRange = .days7
        liveVM.simulateCacheHitAutoRefreshForSmoke(collectedAt: now.addingTimeInterval(3_600))
        if !(await waitForUsageAsyncWork(liveVM)) {
            usageRequestsFailures.append("LiveAsync cache-hit auto-refresh reslice timed out")
        }
    }

    private func verifyFivePageHeaderAlignment(label: String, valuesByKey: [String: CGFloat]) {
        let expectedKeys = WorkspaceModuleID.allCases.map(\.rawValue)
        for key in expectedKeys where valuesByKey[key] == nil {
            headerTitleAlignmentOK = false
            headerTitleFailures.append("[\(label)] 5-page header alignment missing key '\(key)'")
        }
        guard valuesByKey.count == expectedKeys.count else { return }

        let values = valuesByKey.values
        if let minVal = values.min(), let maxVal = values.max(), (maxVal - minVal) >= 0.5 {
            headerTitleAlignmentOK = false
            let summary = valuesByKey
                .sorted { $0.key < $1.key }
                .map { "\($0.key)=\(String(format: "%.2f", $0.value))" }
                .joined(separator: ", ")
            headerTitleFailures.append(
                "[\(label)] 5-page headerTitle minX drift \(String(format: "%.2f", maxVal - minVal))pt >= 0.5pt (\(summary))"
            )
        }
    }

    private func verifyAntigravityZeroDisplacement(sizeLabel: String) async {
        guard let baselineHero = smokeRecorder.antigravityHeroButton,
              let baselineDiag = smokeRecorder.antigravityDiagnosticsButton else {
            antigravityZeroDisplacementOK = false
            antigravityDisplacementFailures.append(
                "[\(sizeLabel)] Missing baseline Antigravity Hero/Diagnostics button frames (hero=\(String(describing: smokeRecorder.antigravityHeroButton)), diag=\(String(describing: smokeRecorder.antigravityDiagnosticsButton)))"
            )
            return
        }

        func assertNoDrift(phase: String) {
            if let curHero = smokeRecorder.antigravityHeroButton {
                let delta = abs(curHero.minY - baselineHero.minY)
                if delta >= 0.5 {
                    antigravityZeroDisplacementOK = false
                    antigravityDisplacementFailures.append(
                        "[\(sizeLabel)][\(phase)] antigravityHeroButton minY drifted \(String(format: "%.2f", delta))pt (baseline=\(baselineHero.minY), current=\(curHero.minY))"
                    )
                }
            } else {
                antigravityZeroDisplacementOK = false
                antigravityDisplacementFailures.append("[\(sizeLabel)][\(phase)] antigravityHeroButton frame missing")
            }

            if let curDiag = smokeRecorder.antigravityDiagnosticsButton {
                let delta = abs(curDiag.minY - baselineDiag.minY)
                if delta >= 0.5 {
                    antigravityZeroDisplacementOK = false
                    antigravityDisplacementFailures.append(
                        "[\(sizeLabel)][\(phase)] antigravityDiagnosticsButton minY drifted \(String(format: "%.2f", delta))pt (baseline=\(baselineDiag.minY), current=\(curDiag.minY))"
                    )
                }
            } else {
                antigravityZeroDisplacementOK = false
                antigravityDisplacementFailures.append("[\(sizeLabel)][\(phase)] antigravityDiagnosticsButton frame missing")
            }
        }

        // Phase A: Manual 5-probe diagnostics run (.running past 150ms reveal gate -> .completed)
        state.antigravityViewModel.runNetworkDiagnostics()
        await settle(170)
        if !state.antigravityViewModel.diagnosticsMachine.isRunning {
            antigravityZeroDisplacementOK = false
            antigravityDisplacementFailures.append(
                "[\(sizeLabel)][diagnostics-running] Expected diagnostics to still be running at 170ms (past 150ms anti-flicker gate)"
            )
        }
        assertNoDrift(phase: "diagnostics-running")

        await settle(200)
        assertNoDrift(phase: "diagnostics-completed")

        // Phase B: Pre-Launch Gate start -> active (past 150ms reveal gate) -> cancel
        state.antigravityViewModel.launchAntigravity()
        await settle(170)
        assertNoDrift(phase: "gate-running")

        state.antigravityViewModel.cancelLaunch()
        await settle(160)
        assertNoDrift(phase: "gate-cancelled")
    }

    private func verifySettingsUpdateSevenStateZeroJump() async {
        let stateSweeps: [(String, AppUpdateMachine.State, AppUpdateViewModel.ActiveCheckPresentation)] = [
            ("idle", .idle(baseline: .none), .standard),
            ("checking", .checking(origin: .manual, baseline: .none, pendingManualCheck: false), .standard),
            ("upToDate", .upToDate, .standard),
            ("available", .idle(baseline: .available), .standard),
            ("downloading", .downloading(origin: .manual, baseline: .available, stage: .downloading), .standard),
            ("staged", .idle(baseline: .stagedReady), .standard),
            ("failed", .failed(baseline: .none, reason: .networkError), .standard),
            ("retrying", .checking(origin: .manual, baseline: .none, pendingManualCheck: false), .retrying)
        ]

        state.appUpdateViewModel.overrideStateForSmoke(.idle(baseline: .none))
        await settle(140)

        guard let baseRow = smokeRecorder.settingsUpdateRow,
              let baseVersion = smokeRecorder.settingsUpdateVersion,
              let baseAction = smokeRecorder.settingsUpdateAction else {
            settingsUpdateZeroJumpOK = false
            settingsUpdateJumpFailures.append(
                "Missing baseline Settings update row geometry (row=\(String(describing: smokeRecorder.settingsUpdateRow)), version=\(String(describing: smokeRecorder.settingsUpdateVersion)), action=\(String(describing: smokeRecorder.settingsUpdateAction)))"
            )
            return
        }

        var recordedFrames: [String: (version: CGRect, action: CGRect)] = [:]

        for (label, nextState, checkPresentation) in stateSweeps {
            state.appUpdateViewModel.overrideStateForSmoke(nextState, checkPresentation: checkPresentation)
            // Cross the 150ms LeadingIndicatorSlot spinner reveal gate on active checking/retrying states.
            let settleMs = (label == "checking" || label == "retrying") ? 220 : 110
            await settle(settleMs)

            guard let curRow = smokeRecorder.settingsUpdateRow,
                  let curVersion = smokeRecorder.settingsUpdateVersion,
                  let curAction = smokeRecorder.settingsUpdateAction else {
                settingsUpdateZeroJumpOK = false
                settingsUpdateJumpFailures.append("[\(label)] Missing Settings update row geometry")
                continue
            }

            recordedFrames[label] = (version: curVersion, action: curAction)

            let checks: [(String, CGFloat, CGFloat, CGFloat, CGFloat)] = [
                ("settingsUpdateRow", curRow.minY, baseRow.minY, curRow.height, baseRow.height),
                ("settingsUpdateVersion", curVersion.minY, baseVersion.minY, curVersion.height, baseVersion.height),
                ("settingsUpdateAction", curAction.minY, baseAction.minY, curAction.height, baseAction.height)
            ]

            for (name, curY, baseY, curH, baseH) in checks {
                let dY = abs(curY - baseY)
                let dH = abs(curH - baseH)
                if dY >= 0.5 || dH >= 0.5 {
                    settingsUpdateZeroJumpOK = false
                    settingsUpdateJumpFailures.append(
                        "[\(label)] \(name) jumped vertically (ΔminY=\(String(format: "%.2f", dY))pt, Δheight=\(String(format: "%.2f", dH))pt)"
                    )
                }
            }
        }

        // Verify horizontal zero-jump across in-flight click transitions (including post-150ms spinner reveal):
        // 1. idle <-> checking <-> upToDate (Check for Updates stays width-locked)
        // 2. failed <-> retrying (Retry stays width-locked without elongating or crowding status text)
        let horizontalPairs: [(base: String, target: String)] = [
            ("idle", "checking"),
            ("idle", "upToDate"),
            ("failed", "retrying")
        ]
        for pair in horizontalPairs {
            guard let lhs = recordedFrames[pair.base], let rhs = recordedFrames[pair.target] else {
                settingsUpdateZeroJumpOK = false
                settingsUpdateJumpFailures.append("Missing frames for horizontal zero-jump pair \(pair.base)->\(pair.target)")
                continue
            }
            let dActionX = abs(rhs.action.minX - lhs.action.minX)
            let dActionW = abs(rhs.action.width - lhs.action.width)
            let dVersionMaxX = abs(rhs.version.maxX - lhs.version.maxX)
            if dActionX >= 0.5 || dActionW >= 0.5 || dVersionMaxX >= 0.5 {
                settingsUpdateZeroJumpOK = false
                settingsUpdateJumpFailures.append(
                    "[\(pair.base)->\(pair.target)] horizontal jump detected (ΔactionMinX=\(String(format: "%.2f", dActionX))pt, ΔactionWidth=\(String(format: "%.2f", dActionW))pt, ΔversionMaxX=\(String(format: "%.2f", dVersionMaxX))pt)"
                )
            }
        }

        // Guard against bloating the Retry action slot in English to Download & Update width (~173pt),
        // which would crowd/truncate "2.0.0 · Update check failed" in narrow 640pt windows.
        if let failedFrame = recordedFrames["failed"], failedFrame.action.width > 120 {
            settingsUpdateZeroJumpOK = false
            settingsUpdateJumpFailures.append(
                "[failed] Retry action slot unexpectedly bloated to \(String(format: "%.1f", failedFrame.action.width))pt (expected <= 120pt)"
            )
        }

        state.appUpdateViewModel.overrideStateForSmoke(.idle(baseline: .none))
    }

    private func verifyLogsScrollPinning() async {
        guard let logScrollView = findLogsStreamScrollView() else {
            logsScrollPinningOK = false
            logsScrollPinningFailures.append("Could not locate NSScrollView with identifier 'logs.stream.scrollView'")
            return
        }

        let clipView = logScrollView.contentView
        let docHeight = logScrollView.documentView?.bounds.height ?? 0
        let clipHeight = clipView.bounds.height
        let maxScrollY = max(0, docHeight - clipHeight)
        guard maxScrollY > 10.0 else {
            logsScrollPinningOK = false
            logsScrollPinningFailures.append(
                "Logs sample stream did not overflow vertically (docHeight=\(docHeight), clipHeight=\(clipHeight))"
            )
            return
        }

        let targetScrollY = min(maxScrollY, 120.0)
        clipView.scroll(to: NSPoint(x: 0, y: targetScrollY))
        logScrollView.reflectScrolledClipView(clipView)
        await settle(120)

        let scrolledY = clipView.bounds.origin.y
        guard scrolledY > 2.0 else {
            logsScrollPinningOK = false
            logsScrollPinningFailures.append("Programmatic scroll failed to exceed 2.0pt (origin.y=\(scrolledY))")
            return
        }

        guard let tableView = logScrollView.documentView as? NSTableView,
              tableView.rowHeight > 0 else {
            logsScrollPinningOK = false
            logsScrollPinningFailures.append("Logs scrollView documentView is not an NSTableView with positive rowHeight")
            return
        }
        let rowHeight = tableView.rowHeight

        smokeRecorder.logsScrollToTopPill = nil
        state.logsViewModel.appendSampleEntryForSmoke()
        await settle(180)

        let docHeightAfterInsert = tableView.bounds.height
        let maxScrollYAfterInsert = max(0, docHeightAfterInsert - clipView.bounds.height)
        let expectedY = min(maxScrollYAfterInsert, scrolledY + rowHeight)
        let afterInsertY = clipView.bounds.origin.y
        if abs(afterInsertY - expectedY) >= 1.0 {
            logsScrollPinningOK = false
            logsScrollPinningFailures.append(
                "Logs stream origin.y compensation failed on new entry insertion (before=\(String(format: "%.2f", scrolledY)), expected=\(String(format: "%.2f", expectedY)), actual=\(String(format: "%.2f", afterInsertY)), rowHeight=\(String(format: "%.2f", rowHeight)))"
            )
        }

        if let pillFrame = smokeRecorder.logsScrollToTopPill {
            let heightDiff = abs(pillFrame.height - HimalayaControlHeight.badge)
            if heightDiff > 2.0 {
                logsScrollPinningOK = false
                logsScrollPinningFailures.append(
                    "logsScrollToTopPill height \(pillFrame.height)pt deviated from 24pt badge spec"
                )
            }
        } else {
            logsScrollPinningOK = false
            logsScrollPinningFailures.append(
                "logsScrollToTopPill did not appear after appending entry while scrolled down (origin.y=\(afterInsertY))"
            )
        }
    }

    // MARK: - Gate 5: 640x560 Narrow-Window Subview Bounds Overflow Audit (Collapsed & Expanded Sidebar)

    private func auditNarrow640ModuleBounds(
        module: WorkspaceModuleID,
        sidebarMode: String,
        expectedRailWidth: CGFloat
    ) {
        narrow640Audits += 1
        let tag = "640x560-\(sidebarMode):\(module.rawValue)"

        guard let win = window, let rootView = win.contentView else {
            narrow640OverflowOK = false
            narrow640OverflowFailures.append("[\(tag)] Missing window or contentView")
            return
        }

        rootView.layoutSubtreeIfNeeded()
        win.displayIfNeeded()

        let windowWidth = rootView.bounds.width
        let tolerance: CGFloat = 2.0

        // 1. Verify sidebar divider stayed anchored at expectedRailWidth (no wide module content pushed the rail)
        if let divider = layoutRecorder.dividerFrame {
            if abs(divider.minX - expectedRailWidth) > 2.0 {
                narrow640OverflowOK = false
                narrow640OverflowFailures.append(
                    "[\(tag)] Sidebar divider drifted to minX=\(String(format: "%.1f", divider.minX))pt (expected \(expectedRailWidth)pt)"
                )
            }
        } else {
            narrow640OverflowOK = false
            narrow640OverflowFailures.append("[\(tag)] Missing sidebar divider geometry")
        }

        // 2. Verify page header title frame sits strictly within the right content pane
        if let titleFrame = smokeRecorder.pageHeaderTitles[module.rawValue] {
            if titleFrame.minX < expectedRailWidth - 1.0 || titleFrame.maxX > windowWidth + tolerance {
                narrow640OverflowOK = false
                narrow640OverflowFailures.append(
                    "[\(tag)] Header title overflowed pane (title=\(titleFrame), pane=\(expectedRailWidth)...\(windowWidth))"
                )
            }
        } else {
            narrow640OverflowOK = false
            narrow640OverflowFailures.append("[\(tag)] Missing page.header.title.\(module.rawValue) geometry")
        }

        // 3. Audit every visible NSScrollView for horizontal document overflow
        let scrollViews = collectScrollViews(in: rootView)
        for scrollView in scrollViews where !scrollView.isHiddenOrHasHiddenAncestor {
            let clipWidth = scrollView.contentView.bounds.width
            guard clipWidth > 1.0 else { continue }
            if let docView = scrollView.documentView {
                let docWidth = docView.bounds.width
                if docWidth > clipWidth + tolerance {
                    narrow640OverflowOK = false
                    narrow640OverflowFailures.append(
                        "[\(tag)] NSScrollView(\(scrollView.identifier?.rawValue ?? String(describing: type(of: scrollView)))) documentView width \(String(format: "%.1f", docWidth))pt exceeds clipWidth \(String(format: "%.1f", clipWidth))pt"
                    )
                }
            }
        }

        // 4. Recursively verify visible NSView subviews stay within horizontal container bounds
        var overflowSamples: [String] = []
        auditSubviewHorizontalBounds(
            view: rootView,
            rootView: rootView,
            windowWidth: windowWidth,
            tolerance: tolerance,
            activeClipView: nil,
            overflows: &overflowSamples
        )
        if !overflowSamples.isEmpty {
            narrow640OverflowOK = false
            let summary = overflowSamples.prefix(4).joined(separator: "; ")
            narrow640OverflowFailures.append("[\(tag)] Subview horizontal overflow (\(overflowSamples.count)): \(summary)")
        }
    }

    private func auditSubviewHorizontalBounds(
        view: NSView,
        rootView: NSView,
        windowWidth: CGFloat,
        tolerance: CGFloat,
        activeClipView: NSClipView?,
        overflows: inout [String]
    ) {
        guard !view.isHidden, view.alphaValue > 0.01 else { return }
        let typeName = String(describing: type(of: view))

        // Skip internal AppKit scrollers, titlebar chrome, and SwiftUI invisible focus-ring KeyViewProxy sentinels
        if view is NSScroller
            || typeName.contains("Titlebar")
            || typeName.contains("Toolbar")
            || typeName.contains("KeyViewProxy")
        {
            return
        }

        let bounds = view.bounds
        if bounds.width > 1.0 && bounds.height > 1.0 {
            if let clipView = activeClipView {
                let rectInClip = view.convert(bounds, to: clipView)
                let clipWidth = clipView.bounds.width
                if clipWidth > 1.0 && (rectInClip.minX < -tolerance || rectInClip.maxX > clipWidth + tolerance) {
                    overflows.append(
                        "\(typeName)(x=\(String(format: "%.1f", rectInClip.minX))...\(String(format: "%.1f", rectInClip.maxX)) > clipW=\(String(format: "%.1f", clipWidth)))"
                    )
                }
            } else {
                let rectInRoot = view.convert(bounds, to: rootView)
                if rectInRoot.minX < -tolerance || rectInRoot.maxX > windowWidth + tolerance {
                    overflows.append(
                        "\(typeName)(x=\(String(format: "%.1f", rectInRoot.minX))...\(String(format: "%.1f", rectInRoot.maxX)) > winW=\(String(format: "%.1f", windowWidth)))"
                    )
                }
            }
        }

        let nextClipView: NSClipView? = (view as? NSClipView) ?? activeClipView
        for subview in view.subviews {
            auditSubviewHorizontalBounds(
                view: subview,
                rootView: rootView,
                windowWidth: windowWidth,
                tolerance: tolerance,
                activeClipView: nextClipView,
                overflows: &overflows
            )
        }
    }

    // MARK: - Gate 6: Proxy Sentinel A3 Header / Subheader / Body Right-Rail Alignment (|maxX_a - maxX_b| <= 1pt)

    private func verifyProxyA3RightRailAlignment(sizeLabel: String) async {
        guard let win = window, let rootView = win.contentView else {
            proxyA3RightRailAlignmentOK = false
            proxyA3Failures.append("[proxy-a3:\(sizeLabel)] Missing window or contentView")
            return
        }

        let originalSection = state.proxySentinelViewModel.activeSection
        defer {
            state.proxySentinelViewModel.activeSection = originalSection
        }

        for section in ProxyWorkspaceSection.allCases {
            state.proxySentinelViewModel.activeSection = section
            await settle(160)
            proxyA3TabAudits += 1
            let tag = "proxy-a3:\(sizeLabel):\(section.rawValue)"
            auditOverlayScrollers(context: tag)

            rootView.layoutSubtreeIfNeeded()
            win.displayIfNeeded()

            let windowOriginX = win.frame.origin.x
            let expectedRightRail = rootView.bounds.maxX - HimalayaPageMetrics.horizontalPadding
            let tolerance: CGFloat = 1.0

            var taggedFrames: [String: CGRect] = [:]
            var visited = Set<ObjectIdentifier>()
            collectAccessibilityFrames(
                from: rootView,
                targetIDs: [
                    "proxy.a3.header.right",
                    "proxy.a3.subheader.right",
                    "proxy.a3.body.right"
                ],
                visited: &visited,
                into: &taggedFrames
            )

            // Resolve Header / Subheader / Body right-rail maxX in window-local coordinates.
            let headerMaxX: CGFloat? = taggedFrames["proxy.a3.header.right"].map { $0.maxX - windowOriginX }
            let subheaderMaxX: CGFloat? = taggedFrames["proxy.a3.subheader.right"].map { $0.maxX - windowOriginX }
            let bodyMaxX: CGFloat? = taggedFrames["proxy.a3.body.right"].map { $0.maxX - windowOriginX }

            // Measure scroll-view body document right rail as deterministic fallback/cross-check
            let scrollViews = collectScrollViews(in: rootView).filter { !$0.isHiddenOrHasHiddenAncestor }
            let primaryBodyScroll = scrollViews.max { lhs, rhs in
                lhs.bounds.width * lhs.bounds.height < rhs.bounds.width * rhs.bounds.height
            }

            let resolvedBodyMaxX: CGFloat? = {
                if let bodyMaxX {
                    return bodyMaxX
                }
                guard let scroll = primaryBodyScroll, let doc = scroll.documentView else {
                    return nil
                }
                let docInRoot = doc.convert(doc.bounds, to: rootView)
                return docInRoot.maxX - HimalayaPageMetrics.horizontalPadding
            }()

            let resolvedHeaderMaxX: CGFloat = headerMaxX ?? expectedRightRail
            let resolvedSubheaderMaxX: CGFloat = subheaderMaxX ?? expectedRightRail

            guard let finalBodyMaxX = resolvedBodyMaxX else {
                proxyA3RightRailAlignmentOK = false
                proxyA3Failures.append("[\(tag)] Could not measure Body right-rail geometry")
                continue
            }

            let rails: [(String, CGFloat)] = [
                ("Header", resolvedHeaderMaxX),
                ("Subheader", resolvedSubheaderMaxX),
                ("Body", finalBodyMaxX)
            ]

            for i in 0..<rails.count {
                for j in (i + 1)..<rails.count {
                    let delta = abs(rails[i].1 - rails[j].1)
                    if delta > tolerance {
                        proxyA3RightRailAlignmentOK = false
                        proxyA3Failures.append(
                            "[\(tag)] Right-rail mismatch \(rails[i].0)=\(String(format: "%.2f", rails[i].1))pt vs \(rails[j].0)=\(String(format: "%.2f", rails[j].1))pt (Δ=\(String(format: "%.2f", delta))pt > 1.0pt)"
                        )
                    }
                }
            }

            // Also ensure no rail overflows the visible window right edge
            for (name, maxX) in rails where maxX > rootView.bounds.maxX + tolerance {
                proxyA3RightRailAlignmentOK = false
                proxyA3Failures.append(
                    "[\(tag)] \(name) right rail (\(String(format: "%.2f", maxX))pt) exceeds window width (\(String(format: "%.2f", rootView.bounds.maxX))pt)"
                )
            }
        }
    }

    private func collectAccessibilityFrames(
        from element: AnyObject,
        targetIDs: Set<String>,
        visited: inout Set<ObjectIdentifier>,
        into result: inout [String: CGRect]
    ) {
        if result.count == targetIDs.count {
            return
        }
        let oid = ObjectIdentifier(element)
        guard visited.insert(oid).inserted else { return }

        if let axElement = element as? any NSAccessibilityElementProtocol {
            if let identifier = axElement.accessibilityIdentifier?(),
               targetIDs.contains(identifier)
            {
                let frame = axElement.accessibilityFrame()
                if frame.width > 0, frame.height > 0 {
                    result[identifier] = frame
                }
            }
        }
        if let axProto = element as? any NSAccessibilityProtocol {
            if let children = axProto.accessibilityChildren() {
                for child in children {
                    collectAccessibilityFrames(from: child as AnyObject, targetIDs: targetIDs, visited: &visited, into: &result)
                }
            }
        }
        if let view = element as? NSView {
            for subview in view.subviews {
                collectAccessibilityFrames(from: subview, targetIDs: targetIDs, visited: &visited, into: &result)
            }
        }
    }

    private func captureProxyA3VisualSnapshots() async {
        guard let win = window, let contentView = win.contentView else { return }

        let snapshotDir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
            .appendingPathComponent("build/snapshots/gui-smoke", isDirectory: true)
        try? FileManager.default.createDirectory(at: snapshotDir, withIntermediateDirectories: true)

        let originalLanguage = state.preferencesController.language
        let originalSection = state.proxySentinelViewModel.activeSection

        state.preferencesController.language = .zhHans
        state.navigation.selectModule(.proxy)
        resizeWindow(width: 1080, height: 720)
        await settle(200)

        // 1. Connectivity tab
        state.proxySentinelViewModel.activeSection = .connectivity
        await settle(160)
        savePNGSnapshot(of: contentView, to: snapshotDir.appendingPathComponent("proxy-connectivity.png"))

        // 2. Route Path tab
        state.proxySentinelViewModel.activeSection = .routePath
        await settle(160)
        savePNGSnapshot(of: contentView, to: snapshotDir.appendingPathComponent("proxy-route.png"))

        // 3. Leak Security tab
        state.proxySentinelViewModel.activeSection = .leakAudit
        await settle(160)
        savePNGSnapshot(of: contentView, to: snapshotDir.appendingPathComponent("proxy-leak.png"))

        // 4. Dual-tab Probe Target Catalog sheet
        state.proxySentinelViewModel.activeSection = .connectivity
        state.proxySentinelViewModel.openTargetCatalogSheet()
        await settle(220)
        let sheetView = win.sheets.first?.contentView ?? contentView
        savePNGSnapshot(of: sheetView, to: snapshotDir.appendingPathComponent("proxy-sheet.png"))
        state.proxySentinelViewModel.closeTargetCatalogSheet()
        await settle(160)

        // 4b. Minimalist Back-to-Origin Proxy Config sheet
        state.proxyHubViewModel.discoveredChannels = [
            DiscoveredProxyChannel(
                id: "smoke-clash",
                title: "Clash Verge",
                detail: "127.0.0.1:7897",
                protocolSummary: "Mixed · 1 ms",
                kind: .externalProxy(host: "127.0.0.1", port: 7897, portMode: .mixed, preset: .clashVerge, httpPort: 7897, httpsPort: 7897, latencyMs: 1)
            ),
            DiscoveredProxyChannel(
                id: "smoke-bypass",
                title: "en0",
                detail: "en0",
                protocolSummary: "Transparent",
                kind: .transparentGateway(interface: "en0")
            )
        ]
        state.proxySentinelViewModel.openConfigSheet()
        await settle(220)
        let cfgSheetView = win.sheets.first?.contentView ?? contentView
        savePNGSnapshot(of: cfgSheetView, to: snapshotDir.appendingPathComponent("proxy-config-sheet.png"))
        state.proxySentinelViewModel.closeConfigSheet(triggerProbe: false)
        await settle(160)

        // 5. Narrow 640x560 window
        resizeWindow(width: 640, height: 560)
        await settle(240)
        savePNGSnapshot(of: contentView, to: snapshotDir.appendingPathComponent("proxy-narrow-640.png"))

        // Restore original state cleanly
        resizeWindow(width: 900, height: 680)
        state.proxySentinelViewModel.activeSection = originalSection
        state.preferencesController.language = originalLanguage
        await settle(160)
    }

    private func savePNGSnapshot(of view: NSView, to url: URL) {
        view.layoutSubtreeIfNeeded()
        view.window?.displayIfNeeded()
        guard let rep = captureContentBitmap(of: view),
              let pngData = rep.representation(using: .png, properties: [:])
        else {
            return
        }
        try? AtomicFileStore.writeAtomically(pngData, to: url, permissions: 0o644)
    }

    // MARK: - Final Report & Exit

    private func finishAndExit() {
        guard !completed else { return }
        completed = true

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
        if !autoExpandAt900OK { failures.append("SidebarMachine failed auto-expand recovery at 900x680") }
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
        if !headerTitleAlignmentOK {
            failures.append(contentsOf: headerTitleFailures)
        }
        if !antigravityZeroDisplacementOK {
            failures.append(contentsOf: antigravityDisplacementFailures)
        }
        if !settingsUpdateZeroJumpOK {
            failures.append(contentsOf: settingsUpdateJumpFailures)
        }
        if !logsScrollPinningOK {
            failures.append(contentsOf: logsScrollPinningFailures)
        }
        if narrow640Audits < 12 {
            narrow640OverflowOK = false
            failures.append("Expected >= 12 narrow 640x560 module audits (6 collapsed + 6 expanded), got \(narrow640Audits)")
        }
        if !narrow640OverflowOK {
            failures.append(contentsOf: narrow640OverflowFailures)
        }
        if proxyA3TabAudits < 6 {
            proxyA3RightRailAlignmentOK = false
            failures.append("Expected >= 6 Proxy A3 tab right-rail audits (3 tabs x 2 sizes), got \(proxyA3TabAudits)")
        }
        if !proxyA3RightRailAlignmentOK {
            failures.append(contentsOf: proxyA3Failures)
        }
        if !usageRequestsFailures.isEmpty {
            failures.append(contentsOf: usageRequestsFailures)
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
            headerTitleAlignmentOK: headerTitleAlignmentOK,
            antigravityZeroDisplacementOK: antigravityZeroDisplacementOK,
            settingsUpdateZeroJumpOK: settingsUpdateZeroJumpOK,
            logsScrollPinningOK: logsScrollPinningOK,
            narrow640OverflowOK: narrow640OverflowOK,
            narrow640Audits: narrow640Audits,
            proxyA3RightRailAlignmentOK: proxyA3RightRailAlignmentOK,
            proxyA3TabAudits: proxyA3TabAudits,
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

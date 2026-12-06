import AppKit
import Foundation
import HimalayaCore
import HimalayaDesign
import HimalayaInfra
import SwiftUI

/// Zero-IO offscreen 2x Retina snapshot exporter (`--dump-ui-snapshots <dir>`).
/// Renders directly via AppKit `NSHostingView` without `AnyView` type erasure or Screen Recording permissions.
@MainActor
public enum SnapshotRenderer {
    public struct SnapshotSpec: Sendable {
        public let filename: String
        public let size: CGSize
        public let colorScheme: ColorScheme
        public let module: WorkspaceModuleID
        public let collapsed: Bool
        public let routingMode: ProxyRoutingMode
        public let portMode: ProxyPortMode
        public let usageTab: UsageViewTab?
        public let usageSessionSheetID: String?
        public let usageAttributionLens: UsageAttributionLens?
        public let usageActivityMode: UsageActivityViewMode?

        public init(
            filename: String,
            size: CGSize,
            colorScheme: ColorScheme,
            module: WorkspaceModuleID,
            collapsed: Bool,
            routingMode: ProxyRoutingMode = .externalProxy,
            portMode: ProxyPortMode = .mixed,
            usageTab: UsageViewTab? = nil,
            usageSessionSheetID: String? = nil,
            usageAttributionLens: UsageAttributionLens? = nil,
            usageActivityMode: UsageActivityViewMode? = nil
        ) {
            self.filename = filename
            self.size = size
            self.colorScheme = colorScheme
            self.module = module
            self.collapsed = collapsed
            self.routingMode = routingMode
            self.portMode = portMode
            self.usageTab = usageTab
            self.usageSessionSheetID = usageSessionSheetID
            self.usageAttributionLens = usageAttributionLens
            self.usageActivityMode = usageActivityMode
        }
    }

    public static let standardSpecs: [SnapshotSpec] = [
        SnapshotSpec(
            filename: "proxy-external-light.png",
            size: CGSize(width: 900, height: 640),
            colorScheme: .light,
            module: .proxy,
            collapsed: false
        ),
        SnapshotSpec(
            filename: "proxy-external-dark.png",
            size: CGSize(width: 900, height: 640),
            colorScheme: .dark,
            module: .proxy,
            collapsed: false
        ),
        SnapshotSpec(
            filename: "proxy-direct-light.png",
            size: CGSize(width: 900, height: 560),
            colorScheme: .light,
            module: .proxy,
            collapsed: false,
            routingMode: .direct
        ),
        SnapshotSpec(
            filename: "proxy-socks5only-light.png",
            size: CGSize(width: 900, height: 640),
            colorScheme: .light,
            module: .proxy,
            collapsed: false,
            routingMode: .externalProxy,
            portMode: .socks5Only
        ),
        SnapshotSpec(
            filename: "proxy-external-collapsed-light-640x560.png",
            size: CGSize(width: 640, height: 560),
            colorScheme: .light,
            module: .proxy,
            collapsed: true
        ),
        SnapshotSpec(
            filename: "proxy-collapsed-dark.png",
            size: CGSize(width: 900, height: 640),
            colorScheme: .dark,
            module: .proxy,
            collapsed: true
        ),
        SnapshotSpec(
            filename: "antigravity-light.png",
            size: CGSize(width: 900, height: 1140),
            colorScheme: .light,
            module: .antigravity,
            collapsed: false
        ),
        SnapshotSpec(
            filename: "antigravity-dark.png",
            size: CGSize(width: 900, height: 1140),
            colorScheme: .dark,
            module: .antigravity,
            collapsed: false
        ),
        SnapshotSpec(
            filename: "antigravity-direct-light.png",
            size: CGSize(width: 900, height: 1140),
            colorScheme: .light,
            module: .antigravity,
            collapsed: false,
            routingMode: .direct
        ),
        SnapshotSpec(
            filename: "antigravity-collapsed-light-640x560.png",
            size: CGSize(width: 640, height: 560),
            colorScheme: .light,
            module: .antigravity,
            collapsed: true
        ),
        SnapshotSpec(
            filename: "usage-light.png",
            size: CGSize(width: 900, height: 920),
            colorScheme: .light,
            module: .usage,
            collapsed: false,
            usageTab: .requests
        ),
        SnapshotSpec(
            filename: "usage-wide-light.png",
            size: CGSize(width: 1080, height: 920),
            colorScheme: .light,
            module: .usage,
            collapsed: false,
            usageTab: .requests
        ),
        SnapshotSpec(
            filename: "usage-dark.png",
            size: CGSize(width: 1080, height: 920),
            colorScheme: .dark,
            module: .usage,
            collapsed: false,
            usageTab: .requests
        ),
        SnapshotSpec(
            filename: "usage-overview-light.png",
            size: CGSize(width: 1080, height: 1680),
            colorScheme: .light,
            module: .usage,
            collapsed: false,
            usageTab: .overview,
            usageAttributionLens: .workspaces,
            usageActivityMode: .weekdayHour
        ),
        SnapshotSpec(
            filename: "usage-overview-dark.png",
            size: CGSize(width: 1080, height: 1680),
            colorScheme: .dark,
            module: .usage,
            collapsed: false,
            usageTab: .overview,
            usageAttributionLens: .workspaces,
            usageActivityMode: .weekdayHour
        ),
        SnapshotSpec(
            filename: "usage-overview-calendar-light.png",
            size: CGSize(width: 1080, height: 1780),
            colorScheme: .light,
            module: .usage,
            collapsed: false,
            usageTab: .overview,
            usageAttributionLens: .effortTiers,
            usageActivityMode: .calendar24Weeks
        ),
        SnapshotSpec(
            filename: "usage-overview-clients-dark.png",
            size: CGSize(width: 1080, height: 1680),
            colorScheme: .dark,
            module: .usage,
            collapsed: false,
            usageTab: .overview,
            usageAttributionLens: .clientSurfaces,
            usageActivityMode: .calendar24Weeks
        ),
        SnapshotSpec(
            filename: "usage-overview-narrow-640.png",
            size: CGSize(width: 640, height: 1420),
            colorScheme: .light,
            module: .usage,
            collapsed: true,
            usageTab: .overview
        ),
        SnapshotSpec(
            filename: "usage-sessions-light.png",
            size: CGSize(width: 1080, height: 860),
            colorScheme: .light,
            module: .usage,
            collapsed: false,
            usageTab: .sessions
        ),
        SnapshotSpec(
            filename: "usage-sessions-dark.png",
            size: CGSize(width: 1080, height: 860),
            colorScheme: .dark,
            module: .usage,
            collapsed: false,
            usageTab: .sessions
        ),
        SnapshotSpec(
            filename: "usage-session-sheet-light.png",
            size: CGSize(width: 600, height: 680),
            colorScheme: .light,
            module: .usage,
            collapsed: false,
            usageTab: .sessions,
            usageSessionSheetID: "smoke-swarm-root"
        ),
        SnapshotSpec(
            filename: "usage-collapsed-light-640x560.png",
            size: CGSize(width: 640, height: 560),
            colorScheme: .light,
            module: .usage,
            collapsed: true,
            usageTab: .overview
        ),
        SnapshotSpec(
            filename: "logs-light.png",
            size: CGSize(width: 900, height: 640),
            colorScheme: .light,
            module: .logs,
            collapsed: false
        ),
        SnapshotSpec(
            filename: "logs-collapsed-light-640x560.png",
            size: CGSize(width: 640, height: 560),
            colorScheme: .light,
            module: .logs,
            collapsed: true
        ),
        SnapshotSpec(
            filename: "settings-light.png",
            size: CGSize(width: 900, height: 640),
            colorScheme: .light,
            module: .settings,
            collapsed: false
        ),
        SnapshotSpec(
            filename: "settings-collapsed-light-640x560.png",
            size: CGSize(width: 640, height: 560),
            colorScheme: .light,
            module: .settings,
            collapsed: true
        ),
        SnapshotSpec(
            filename: "proxy-expanded-light-640x560.png",
            size: CGSize(width: 640, height: 560),
            colorScheme: .light,
            module: .proxy,
            collapsed: false
        ),
        SnapshotSpec(
            filename: "antigravity-expanded-light-640x560.png",
            size: CGSize(width: 640, height: 560),
            colorScheme: .light,
            module: .antigravity,
            collapsed: false
        ),
        SnapshotSpec(
            filename: "usage-expanded-light-640x560.png",
            size: CGSize(width: 640, height: 560),
            colorScheme: .light,
            module: .usage,
            collapsed: false
        ),
        SnapshotSpec(
            filename: "logs-expanded-light-640x560.png",
            size: CGSize(width: 640, height: 560),
            colorScheme: .light,
            module: .logs,
            collapsed: false
        ),
        SnapshotSpec(
            filename: "settings-expanded-light-640x560.png",
            size: CGSize(width: 640, height: 560),
            colorScheme: .light,
            module: .settings,
            collapsed: false
        )
    ]

    public static func renderAll(to outputDir: URL) throws {
        _ = NSApplication.shared
        try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)

        for spec in standardSpecs {
            let pngData: Data
            if let sheetSessionID = spec.usageSessionSheetID {
                let sheetView = makeUsageSessionSheetSnapshotView(for: spec, sessionID: sheetSessionID)
                pngData = try renderRetinaPNG(view: sheetView, size: spec.size, isDark: spec.colorScheme == .dark)
            } else {
                let view = makeSnapshotView(for: spec)
                pngData = try renderRetinaPNG(view: view, size: spec.size, isDark: spec.colorScheme == .dark)
            }
            let destURL = outputDir.appendingPathComponent(spec.filename)
            try pngData.write(to: destURL, options: .atomic)
        }
    }

    private static func makeUsageSessionSheetSnapshotView(for spec: SnapshotSpec, sessionID: String) -> some View {
        let prefs = AppPreferences(
            appearance: spec.colorScheme == .dark ? .dark : .light,
            palette: .alpenglow,
            language: .zhHans,
            autoCollapseSidebar: true,
            menuBarEnabled: true,
            launchAtLogin: false
        )
        let prefsCtrl = AppPreferencesController(enableDiskPersistence: false, overridePreferences: prefs)
        let sample = UsageAggregateSnapshot.smokeSample
        let session = sample.sessionTrees.first { $0.rootConversationID == sessionID } ?? sample.sessionTrees[0]
        let theme = HimalayaTheme(palette: prefs.palette, colorScheme: spec.colorScheme)

        return UsageSessionDetailSheet(
            session: session,
            hasPricedData: sample.pricedRequests > 0,
            hasConversationMetadata: sample.hasConversationMetadata,
            l10n: prefsCtrl.l10n,
            onCopySessionID: { _ in },
            onCopySummary: { _ in },
            onCopyStepSummary: { _ in },
            onClose: {}
        )
        .frame(width: spec.size.width, height: spec.size.height)
        .environment(\.himalayaTheme, theme)
        .environment(\.colorScheme, spec.colorScheme)
    }

    private static func makeSnapshotView(for spec: SnapshotSpec) -> some View {
        let prefs = AppPreferences(
            appearance: spec.colorScheme == .dark ? .dark : .light,
            palette: .alpenglow,
            language: .zhHans,
            autoCollapseSidebar: true,
            menuBarEnabled: true,
            launchAtLogin: false
        )
        let prefsCtrl = AppPreferencesController(enableDiskPersistence: false, overridePreferences: prefs)

        var cfg = ProxyConfig()
        cfg.routingMode = spec.routingMode
        cfg.preset = (spec.portMode == .socks5Only) ? .custom : .clashVerge
        cfg.portMode = spec.portMode
        cfg.host = "127.0.0.1"
        cfg.mixedPort = 7897
        cfg.socksPort = (spec.portMode == .socks5Only) ? 1080 : 7897
        cfg.httpPort = 7897
        cfg.httpsPort = 7897
        cfg.selectedSourceAppPath = "/tmp/MockAntigravity.app"

        let snapshotCheckedAt = Calendar.current.date(
            from: DateComponents(year: 2026, month: 5, day: 1, hour: 14, minute: 20, second: 8)
        ) ?? Date(timeIntervalSince1970: 1_777_645_208)

        let health = ProxyHealthReport(
            isHealthy: true,
            latencyMs: (spec.routingMode == .direct) ? 0 : 14,
            socksReachable: spec.routingMode == .externalProxy,
            httpReachable: spec.routingMode == .externalProxy && spec.portMode != .socks5Only,
            httpsReachable: spec.routingMode == .externalProxy && spec.portMode != .socks5Only,
            checkedAt: snapshotCheckedAt
        )

        let proxyVM = ProxyHubViewModel(
            enableIO: false,
            overrideConfig: cfg,
            overrideHealth: health,
            autoStartTasks: false,
            l10nProvider: { prefsCtrl.l10n }
        )

        let mockApps = [
            DiscoveredApp(
                name: "Antigravity",
                path: "/tmp/MockAntigravity.app",
                bundleIdentifier: "com.example.mock.antigravity",
                version: "1.0.0"
            )
        ]
        let sandboxConflictDetector = OriginalAppConflictDetector(
            singletonLockURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("himalaya-snapshot-sandbox/SingletonLock"),
            runningAppsProvider: { [] },
            isPIDAlive: { _ in false }
        )
        let mockDiagnostics = SnapshotMockDiagnosticsService()
        let agVM = AntigravityViewModel(
            proxyHub: proxyVM,
            conflictDetector: sandboxConflictDetector,
            diagnosticsService: mockDiagnostics,
            enableIO: false,
            overrideDiscoveredApps: mockApps,
            overrideDiscoveredAgyCLI: DiscoveredAgyCLI(path: "/usr/local/bin/agy"),
            overrideHomebrewAvailable: true,
            autoStartTasks: false,
            l10nProvider: { prefsCtrl.l10n }
        )
        let usageSample = UsageAggregateSnapshot.smokeSample
        let usageVM = UsageViewModel(
            proxyHub: proxyVM,
            preferencesController: prefsCtrl,
            enableIO: false,
            overrideSnapshot: usageSample,
            overridePricingBaseline: .remoteCached(source: .modelsDev, isStale: false),
            overridePricingRefreshedAt: usageSample.generatedAt.addingTimeInterval(-120),
            overrideReferenceDate: usageSample.generatedAt
        )
        if let usageTab = spec.usageTab {
            usageVM.selectActiveTab(usageTab)
        }
        if let attributionLens = spec.usageAttributionLens {
            usageVM.selectAttributionLens(attributionLens)
        }
        if let activityMode = spec.usageActivityMode {
            usageVM.selectActivityViewMode(activityMode)
        }
        let logsVM = LogsViewModel(
            preferencesController: prefsCtrl,
            enableIO: false,
            overrideSnapshot: LogsViewModel.makeSampleSnapshot(minimumLevel: .info, evictedCount: 18)
        )
        let updateVM = AppUpdateViewModel(
            proxyHub: proxyVM,
            preferencesController: prefsCtrl,
            enableIO: false,
            l10nProvider: { prefsCtrl.l10n },
            overrideVersion: "2.0.0",
            overrideBuild: "200"
        )

        let l10n = prefsCtrl.l10n
        let theme = HimalayaTheme(palette: prefs.palette, colorScheme: spec.colorScheme)
        let sidebar = SidebarMachine(
            initialState: spec.collapsed ? .collapsed(origin: .userOverride) : .expanded(origin: .auto)
        )
        var moduleBadges: [WorkspaceModuleID: StatusDotTone] = [:]
        if let proxyBadge = proxyVM.sidebarBadgeTone {
            moduleBadges[.proxy] = proxyBadge
        }
        if let agBadge = agVM.sidebarBadgeTone {
            moduleBadges[.antigravity] = agBadge
        }
        if let usageBadge = usageVM.sidebarBadgeTone {
            moduleBadges[.usage] = usageBadge
        }
        if let updateBadge = updateVM.sidebarBadgeTone {
            moduleBadges[.settings] = updateBadge
        }

        return AppShellView(
            selectedModule: .constant(spec.module),
            sidebarMachine: .constant(sidebar),
            autoCollapseSidebar: false,
            isFullScreen: false,
            l10n: l10n,
            moduleBadges: moduleBadges
        ) { moduleID in
            switch moduleID {
            case .proxy:
                ProxyHubModuleView(viewModel: proxyVM, l10n: l10n)
            case .antigravity:
                AntigravityModuleView(viewModel: agVM, proxyHub: proxyVM, l10n: l10n)
            case .usage:
                UsageModuleView(viewModel: usageVM, l10n: l10n)
            case .logs:
                LogsModuleView(viewModel: logsVM, l10n: l10n)
            case .settings:
                SettingsModuleView(
                    preferencesController: prefsCtrl,
                    appUpdateViewModel: updateVM,
                    l10n: l10n
                )
            }
        }
        .frame(width: spec.size.width, height: spec.size.height)
        .environment(\.himalayaTheme, theme)
        .environment(\.colorScheme, spec.colorScheme)
    }

    private static func renderRetinaPNG<Content: View>(view: Content, size: CGSize, isDark: Bool) throws -> Data {
        let scale: CGFloat = 2.0
        let hostingView = NSHostingView(rootView: view)
        hostingView.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
        hostingView.frame = CGRect(origin: .zero, size: size)

        // Attach to an offscreen borderless window so AppKit lays out SwiftUI cleanly at 2x
        let window = NSWindow(
            contentRect: CGRect(origin: .zero, size: size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.appearance = hostingView.appearance
        window.contentView = hostingView
        hostingView.layoutSubtreeIfNeeded()

        let pixelW = Int(size.width * scale)
        let pixelH = Int(size.height * scale)

        guard let rep = NSBitmapImageRep(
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
            throw NSError(
                domain: "SnapshotRenderer",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Failed to allocate 2x bitmap"]
            )
        }
        rep.size = size

        NSGraphicsContext.saveGraphicsState()
        if let ctx = NSGraphicsContext(bitmapImageRep: rep) {
            NSGraphicsContext.current = ctx
            ctx.imageInterpolation = .high
            hostingView.displayIgnoringOpacity(hostingView.bounds, in: ctx)
        }
        NSGraphicsContext.restoreGraphicsState()

        window.contentView = nil
        window.orderOut(nil)

        guard let pngData = rep.representation(using: .png, properties: [:]) else {
            throw NSError(
                domain: "SnapshotRenderer",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Failed to encode PNG"]
            )
        }
        return pngData
    }
}

/// Deterministic zero-network mock diagnostic probe runner for offscreen snapshots.
/// Strictly emits all 5 `onProbeStarted` + `onProbeCompleted` callbacks in canonical order.
private struct SnapshotMockDiagnosticsService: NetworkDiagnosticsProbing, Sendable {
    func runDiagnostics(
        context: NetworkDiagnosticsContext,
        onProbeStarted: @escaping @Sendable (DiagnosticProbeID) async -> Void,
        onProbeCompleted: @escaping @Sendable (DiagnosticProbeResult) async -> Void
    ) async throws -> NetworkDiagnosticsRunOutput {
        let rows: [DiagnosticProbeResult] = [
            DiagnosticProbeResult(
                probe: .localProxyHandshake,
                severity: .pass,
                summary: "SOCKS5 + HTTP · 14 ms",
                detailLines: ["endpoint=\(context.config.normalizedHost):\(context.config.effectiveSocksPort)"],
                latencyMs: 14
            ),
            DiagnosticProbeResult(
                probe: .egressGeo,
                severity: .pass,
                summary: "US · 118 ms",
                detailLines: ["country=US"],
                latencyMs: 118,
                egressIP: "203.0.113.42",
                egressCountryCode: "US"
            ),
            DiagnosticProbeResult(
                probe: .upstreamTLS,
                severity: .pass,
                summary: "HTTPS 204 · 142 ms",
                detailLines: ["gstatic=204", "googleapis=tls-ok"],
                latencyMs: 142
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
            await onProbeCompleted(row)
        }
        return NetworkDiagnosticsRunOutput(
            rows: rows,
            endpointSummary: "\(context.config.normalizedHost):\(context.config.effectiveSocksPort)",
            elapsedMs: 180
        )
    }
}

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
        public let sourceMode: ProxySourceMode
    }

    public static let standardSpecs: [SnapshotSpec] = [
        SnapshotSpec(
            filename: "proxy-external-light.png",
            size: CGSize(width: 900, height: 640),
            colorScheme: .light,
            module: .proxy,
            collapsed: false,
            sourceMode: .external
        ),
        SnapshotSpec(
            filename: "proxy-external-dark.png",
            size: CGSize(width: 900, height: 640),
            colorScheme: .dark,
            module: .proxy,
            collapsed: false,
            sourceMode: .external
        ),
        SnapshotSpec(
            filename: "proxy-managed-light.png",
            size: CGSize(width: 900, height: 640),
            colorScheme: .light,
            module: .proxy,
            collapsed: false,
            sourceMode: .managedSingBox
        ),
        SnapshotSpec(
            filename: "proxy-managed-dark.png",
            size: CGSize(width: 900, height: 640),
            colorScheme: .dark,
            module: .proxy,
            collapsed: false,
            sourceMode: .managedSingBox
        ),
        SnapshotSpec(
            filename: "proxy-external-collapsed-light-640x560.png",
            size: CGSize(width: 640, height: 560),
            colorScheme: .light,
            module: .proxy,
            collapsed: true,
            sourceMode: .external
        ),
        SnapshotSpec(
            filename: "proxy-managed-collapsed-dark-640x560.png",
            size: CGSize(width: 640, height: 560),
            colorScheme: .dark,
            module: .proxy,
            collapsed: true,
            sourceMode: .managedSingBox
        ),
        SnapshotSpec(
            filename: "proxy-collapsed-light.png",
            size: CGSize(width: 900, height: 640),
            colorScheme: .light,
            module: .proxy,
            collapsed: true,
            sourceMode: .managedSingBox
        ),
        SnapshotSpec(
            filename: "proxy-collapsed-dark.png",
            size: CGSize(width: 900, height: 640),
            colorScheme: .dark,
            module: .proxy,
            collapsed: true,
            sourceMode: .managedSingBox
        ),
        SnapshotSpec(
            filename: "antigravity-light.png",
            size: CGSize(width: 900, height: 640),
            colorScheme: .light,
            module: .antigravity,
            collapsed: false,
            sourceMode: .managedSingBox
        ),
        SnapshotSpec(
            filename: "antigravity-collapsed-light-640x560.png",
            size: CGSize(width: 640, height: 560),
            colorScheme: .light,
            module: .antigravity,
            collapsed: true,
            sourceMode: .managedSingBox
        ),
        SnapshotSpec(
            filename: "usage-light.png",
            size: CGSize(width: 900, height: 640),
            colorScheme: .light,
            module: .usage,
            collapsed: false,
            sourceMode: .managedSingBox
        ),
        SnapshotSpec(
            filename: "usage-dark.png",
            size: CGSize(width: 900, height: 640),
            colorScheme: .dark,
            module: .usage,
            collapsed: false,
            sourceMode: .managedSingBox
        ),
        SnapshotSpec(
            filename: "usage-collapsed-light-640x560.png",
            size: CGSize(width: 640, height: 560),
            colorScheme: .light,
            module: .usage,
            collapsed: true,
            sourceMode: .managedSingBox
        ),
        SnapshotSpec(
            filename: "logs-light.png",
            size: CGSize(width: 900, height: 640),
            colorScheme: .light,
            module: .logs,
            collapsed: false,
            sourceMode: .managedSingBox
        ),
        SnapshotSpec(
            filename: "settings-light.png",
            size: CGSize(width: 900, height: 640),
            colorScheme: .light,
            module: .settings,
            collapsed: false,
            sourceMode: .managedSingBox
        )
    ]

    public static func renderAll(to outputDir: URL) throws {
        _ = NSApplication.shared
        try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)

        for spec in standardSpecs {
            let view = makeSnapshotView(for: spec)
            let pngData = try renderRetinaPNG(view: view, size: spec.size, isDark: spec.colorScheme == .dark)
            let destURL = outputDir.appendingPathComponent(spec.filename)
            try pngData.write(to: destURL, options: .atomic)
        }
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

        let sampleNodes = [
            SingBoxParsedNode(
                tag: "Tokyo-AnyTLS-01",
                protocolType: "anytls",
                server: "jp1.example.net",
                serverPort: 443,
                transport: .tcp,
                outboundJSON: [:]
            ),
            SingBoxParsedNode(
                tag: "Singapore-VLESS-Reality",
                protocolType: "vless",
                server: "sg1.example.net",
                serverPort: 443,
                transport: .tcp,
                outboundJSON: [:]
            ),
            SingBoxParsedNode(
                tag: "US-West-Hy2",
                protocolType: "hysteria2",
                server: "us1.example.net",
                serverPort: 8443,
                transport: .udp,
                outboundJSON: [:]
            )
        ]

        var cfg = ProxyConfig()
        cfg.sourceMode = spec.sourceMode
        cfg.portMode = .mixed
        cfg.probeMode = .auto
        if spec.sourceMode == .external {
            cfg.preset = .custom
            cfg.host = "192.168.31.123"
            cfg.mixedPort = 7893
            cfg.socksPort = 7893
            cfg.httpPort = 7893
            cfg.httpsPort = 7893
        } else {
            cfg.preset = .singBox
            cfg.host = "127.0.0.1"
            cfg.mixedPort = 2081
            cfg.socksPort = 2081
            cfg.httpPort = 2081
            cfg.httpsPort = 2081
        }
        cfg.selectedSourceAppPath = "/Applications/Antigravity.app"

        let profile = SingBoxProfileConfig(
            listenPort: 2081,
            routingMode: .failClosed2081,
            parsedNodes: sampleNodes,
            autoStartOnLogin: true
        )

        let sbStatus = ManagedSingBoxStatus(
            isInstalled: true,
            version: .v1_14,
            isRunning: true,
            runningPID: 4242,
            hasValidConfig: true,
            isLaunchAgentEnabled: true,
            isManuallyPaused: false,
            localImportCandidatePath: nil
        )

        let snapshotCheckedAt = Calendar.current.date(
            from: DateComponents(year: 2026, month: 5, day: 1, hour: 14, minute: 20, second: 8)
        ) ?? Date(timeIntervalSince1970: 1_777_645_208)

        let health = ProxyHealthReport(
            isHealthy: true,
            latencyMs: 14,
            socksReachable: true,
            httpReachable: true,
            httpsReachable: true,
            checkedAt: snapshotCheckedAt
        )

        let proxyVM = ProxyHubViewModel(
            enableIO: false,
            overrideConfig: cfg,
            overrideProfile: profile,
            overrideSingBoxStatus: sbStatus,
            overrideHealth: health
        )

        let mockApps = [
            DiscoveredApp(
                name: "Antigravity",
                path: "/Applications/Antigravity.app",
                bundleIdentifier: "com.google.antigravity",
                version: "1.0.0"
            )
        ]
        let agVM = AntigravityViewModel(
            proxyHub: proxyVM,
            enableIO: false,
            overrideDiscoveredApps: mockApps,
            overrideRuntimeExists: true,
            overrideHomebrewAvailable: true
        )
        let usageSample = UsageAggregateSnapshot.smokeSample
        let usageVM = UsageViewModel(
            proxyHub: proxyVM,
            enableIO: false,
            overrideSnapshot: usageSample,
            overridePricingBaseline: .remoteCached(source: .modelsDev, isStale: false),
            overridePricingRefreshedAt: usageSample.generatedAt.addingTimeInterval(-120),
            overrideReferenceDate: usageSample.generatedAt
        )
        let logsVM = LogsViewModel(
            preferencesController: prefsCtrl,
            enableIO: false,
            overrideSnapshot: LogsViewModel.makeSampleSnapshot(minimumLevel: .info, evictedCount: 18)
        )
        let updateVM = AppUpdateViewModel(
            enableIO: false,
            overrideVersion: "0.6.0",
            overrideBuild: "60"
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
                AntigravityModuleView(viewModel: agVM, l10n: l10n)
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

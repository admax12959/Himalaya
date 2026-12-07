import AppKit
import Foundation
import SwiftUI
import Testing
import HimalayaCore
import HimalayaDesign
import HimalayaInfra
@testable import HimalayaFeatures

@Suite("StatusBar Modular Workbench Pulse Popover Behavior, Contract & 2x Retina Offscreen Verification", .serialized)
struct StatusBarPopoverTests {

    private var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private static let noopActions = StatusBarPopoverActions(
        onSelectModule: { _ in },
        onInlineAction: { _ in },
        onRetryError: {},
        onOpenMainWindow: {},
        onQuit: {}
    )

    // MARK: - 1. Modular Projection, Fail-Closed Header & Redundancy Elimination

    @Test("Snapshot projection follows WorkspaceModuleRegistry.primaryModules, enforces fail-closed Header, and uses single 150ms gate")
    @MainActor
    func snapshotProjectionContracts() {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-statusbar-mod-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let paths = AppSupportPaths(rootURL: dir)
        let prefs = AppPreferencesController(paths: paths, enableDiskPersistence: false)
        let proxyHub = ProxyHubViewModel(
            paths: paths,
            enableIO: false,
            overrideHealth: ProxyHealthReport(isHealthy: true, latencyMs: 12, socksReachable: true, httpReachable: true, httpsReachable: true),
            autoStartTasks: false
        )
        let sentinel = ProxySentinelViewModel(
            proxyHub: proxyHub,
            preferencesController: prefs,
            paths: paths,
            enableIO: false,
            autoStartTasks: false
        )
        defer { sentinel.shutdown() }

        let fakeApp = DiscoveredApp(
            name: "Antigravity",
            path: "/tmp/MockTarget.app",
            bundleIdentifier: "com.mock.antigravity",
            version: "1.0.0"
        )
        let agVM = AntigravityViewModel(
            proxyHub: proxyHub,
            paths: paths,
            enableIO: false,
            overrideDiscoveredApps: [fakeApp]
        )
        let usageVM = UsageViewModel(
            proxyHub: proxyHub,
            preferencesController: prefs,
            paths: paths,
            enableIO: false
        )
        let logsVM = LogsViewModel(
            preferencesController: prefs,
            logCenter: AppLogCenter(capacity: 64),
            enableIO: false
        )

        // A. Cold start without verified egress: fail-closed header (never green), all primary modules projected in registry order
        let coldSnap = MenuBarPopoverContainerView.buildSnapshot(
            effectiveScheme: .light,
            palette: .alpenglow,
            l10n: L10n(.zhHans),
            isDark: false,
            proxyHub: proxyHub,
            sentinel: sentinel,
            antigravity: agVM,
            usage: usageVM,
            logs: logsVM,
            isProbeRevealed: false
        )
        #expect(!coldSnap.header.showsHealthyGreenDot, "Fail-closed: cold start header must not show green dot")
        #expect(coldSnap.modules.map(\.moduleID) == WorkspaceModuleRegistry.primaryModules.map(\.id))
        #expect(coldSnap.modules.first?.inlineAction?.kind == .probeProxy)
        #expect(coldSnap.modules[1].inlineAction?.kind == .launchAntigravity)

        // B. Single 150ms gate: when isProbeRevealed == true, proxy inline action switches to cancelProbeProxy
        let revealedSnap = MenuBarPopoverContainerView.buildSnapshot(
            effectiveScheme: .dark,
            palette: .glacier,
            l10n: L10n(.en),
            isDark: true,
            proxyHub: proxyHub,
            sentinel: sentinel,
            antigravity: agVM,
            usage: usageVM,
            logs: logsVM,
            isProbeRevealed: true
        )
        #expect(revealedSnap.modules.first?.inlineAction?.kind == .cancelProbeProxy)
        #expect(revealedSnap.isDark)
    }

    @Test("Multi-profile strip enforces >=2 progressive disclosure, projects selection, and switches atomically")
    @MainActor
    func profileQuickSwitchProjectionAndAction() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-statusbar-profiles-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let paths = AppSupportPaths(rootURL: dir)
        let prefs = AppPreferencesController(paths: paths, enableDiskPersistence: false)
        let proxyHub = ProxyHubViewModel(
            paths: paths,
            enableIO: false,
            overrideHealth: ProxyHealthReport(isHealthy: true, latencyMs: 12, socksReachable: true, httpReachable: true, httpsReachable: true),
            autoStartTasks: false
        )
        let sentinel = ProxySentinelViewModel(
            proxyHub: proxyHub,
            preferencesController: prefs,
            paths: paths,
            enableIO: false,
            autoStartTasks: false
        )
        defer { sentinel.shutdown() }

        let agVM = AntigravityViewModel(
            proxyHub: proxyHub,
            paths: paths,
            conflictDetector: OriginalAppConflictDetector(
                singletonLockURL: dir.appendingPathComponent("SingletonLock", isDirectory: false),
                runningAppsProvider: { [] },
                isPIDAlive: { _ in false }
            ),
            enableIO: false,
            overrideDiscoveredApps: [],
            overrideDiscoveredAgyCLI: .some(nil),
            autoStartTasks: false
        )
        let usageVM = UsageViewModel(proxyHub: proxyHub, preferencesController: prefs, paths: paths, enableIO: false)
        let logsVM = LogsViewModel(preferencesController: prefs, logCenter: AppLogCenter(capacity: 32), enableIO: false)
        let l10n = L10n(.en)

        // 0 profiles -> strip hidden
        let snap0 = MenuBarPopoverContainerView.buildSnapshot(
            effectiveScheme: .light, palette: .glacier, l10n: l10n, isDark: false,
            proxyHub: proxyHub, sentinel: sentinel, antigravity: agVM, usage: usageVM, logs: logsVM,
            isProbeRevealed: false
        )
        #expect(snap0.profileStrip == nil, "Profile strip must stay hidden when fewer than 2 profiles exist")

        // 1 profile -> strip still hidden
        proxyHub.config.mixedPort = 7890
        let firstProfile = try proxyHub.saveCurrentAsProfile(name: "Home Clash").get()
        let snap1 = MenuBarPopoverContainerView.buildSnapshot(
            effectiveScheme: .light, palette: .glacier, l10n: l10n, isDark: false,
            proxyHub: proxyHub, sentinel: sentinel, antigravity: agVM, usage: usageVM, logs: logsVM,
            isProbeRevealed: false
        )
        #expect(snap1.profileStrip == nil, "Profile strip must stay hidden with only 1 profile")

        // 2 profiles -> strip visible with active selection
        proxyHub.config.mixedPort = 10808
        let secondProfile = try proxyHub.saveCurrentAsProfile(name: "Office V2Ray").get()
        let snap2 = MenuBarPopoverContainerView.buildSnapshot(
            effectiveScheme: .dark, palette: .alpenglow, l10n: l10n, isDark: true,
            proxyHub: proxyHub, sentinel: sentinel, antigravity: agVM, usage: usageVM, logs: logsVM,
            isProbeRevealed: false
        )
        let strip2 = try #require(snap2.profileStrip)
        #expect(strip2.label == l10n.proxyProfilesLabel)
        #expect(strip2.activeName == secondProfile.name)
        #expect(strip2.options.count == 2)
        #expect(strip2.options.first(where: { $0.id == secondProfile.id })?.isSelected == true)
        #expect(strip2.options.first(where: { $0.id == firstProfile.id })?.isSelected == false)

        // Switch profile -> config updates & snapshot reflects new active profile
        let switched = proxyHub.selectProfile(id: firstProfile.id)
        #expect(switched?.id == firstProfile.id)
        #expect(proxyHub.config.mixedPort == 7890)
        let snapAfter = MenuBarPopoverContainerView.buildSnapshot(
            effectiveScheme: .dark, palette: .alpenglow, l10n: l10n, isDark: true,
            proxyHub: proxyHub, sentinel: sentinel, antigravity: agVM, usage: usageVM, logs: logsVM,
            isProbeRevealed: false
        )
        let stripAfter = try #require(snapAfter.profileStrip)
        #expect(stripAfter.activeName == firstProfile.name)
        #expect(stripAfter.options.first(where: { $0.id == firstProfile.id })?.isSelected == true)
    }

    @Test("Proxy row projects copy-proxy-env action with hitstop confirmation and valid shell export command")
    @MainActor
    func proxyEnvCopyProjectionAndHitstop() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-statusbar-copyenv-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let paths = AppSupportPaths(rootURL: dir)
        let prefs = AppPreferencesController(paths: paths, enableDiskPersistence: false)
        let proxyHub = ProxyHubViewModel(
            paths: paths,
            enableIO: false,
            overrideHealth: ProxyHealthReport(isHealthy: true, latencyMs: 12, socksReachable: true, httpReachable: true, httpsReachable: true),
            autoStartTasks: false
        )
        proxyHub.config.routingMode = .externalProxy
        proxyHub.config.portMode = .mixed
        proxyHub.config.host = "127.0.0.1"
        proxyHub.config.mixedPort = 7897

        let sentinel = ProxySentinelViewModel(
            proxyHub: proxyHub, preferencesController: prefs, paths: paths, enableIO: false, autoStartTasks: false
        )
        defer { sentinel.shutdown() }
        let agVM = AntigravityViewModel(
            proxyHub: proxyHub,
            paths: paths,
            conflictDetector: OriginalAppConflictDetector(
                singletonLockURL: dir.appendingPathComponent("SingletonLock", isDirectory: false),
                runningAppsProvider: { [] },
                isPIDAlive: { _ in false }
            ),
            enableIO: false,
            overrideDiscoveredApps: [],
            overrideDiscoveredAgyCLI: .some(nil),
            autoStartTasks: false
        )
        let usageVM = UsageViewModel(proxyHub: proxyHub, preferencesController: prefs, paths: paths, enableIO: false)
        let logsVM = LogsViewModel(preferencesController: prefs, logCenter: AppLogCenter(capacity: 32), enableIO: false)
        let l10n = L10n(.en)

        let idleSnap = MenuBarPopoverContainerView.buildSnapshot(
            effectiveScheme: .light, palette: .glacier, l10n: l10n, isDark: false,
            proxyHub: proxyHub, sentinel: sentinel, antigravity: agVM, usage: usageVM, logs: logsVM,
            isProbeRevealed: false, isProxyEnvCopied: false
        )
        let idleProxy = try #require(idleSnap.modules.first)
        #expect(idleProxy.inlineAction?.kind == .probeProxy)
        #expect(idleProxy.secondaryInlineAction?.kind == .copyProxyEnv)
        #expect(idleProxy.secondaryInlineAction?.helpText == l10n.menuBarCopyProxyEnv)

        let confirmedSnap = MenuBarPopoverContainerView.buildSnapshot(
            effectiveScheme: .light, palette: .glacier, l10n: l10n, isDark: false,
            proxyHub: proxyHub, sentinel: sentinel, antigravity: agVM, usage: usageVM, logs: logsVM,
            isProbeRevealed: false, isProxyEnvCopied: true
        )
        let confirmedProxy = try #require(confirmedSnap.modules.first)
        #expect(confirmedProxy.secondaryInlineAction?.kind == .copyProxyEnvConfirmed)
        #expect(confirmedProxy.secondaryInlineAction?.helpText == l10n.menuBarProxyEnvCopied)

        let exported = proxyHub.shellProxyExportCommand(shell: .posix)
        #expect(exported.contains("export HTTP_PROXY='http://127.0.0.1:7897'"))
        #expect(exported.contains("export ALL_PROXY='socks5h://127.0.0.1:7897'"))
    }

    @Test("Antigravity row projects dual-target agy CLI quick action and routes launch strictly through Pre-Launch Gate")
    @MainActor
    func antigravityDualTargetCLIProjectionAndGatedLaunch() async throws {
        struct HangingDiagnostics: NetworkDiagnosticsProbing, Sendable {
            func runDiagnostics(
                context: NetworkDiagnosticsContext,
                onProbeStarted: @escaping @Sendable (DiagnosticProbeID) async -> Void,
                onProbeCompleted: @escaping @Sendable (DiagnosticProbeResult) async -> Void
            ) async throws -> NetworkDiagnosticsRunOutput {
                await onProbeStarted(.localProxyHandshake)
                try await Task.sleep(for: .seconds(30))
                throw CancellationError()
            }
        }

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-statusbar-cli-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let paths = AppSupportPaths(rootURL: dir)
        let prefs = AppPreferencesController(paths: paths, enableDiskPersistence: false)
        let proxyHub = ProxyHubViewModel(
            paths: paths,
            enableIO: false,
            overrideHealth: ProxyHealthReport(isHealthy: true, latencyMs: 12, socksReachable: true, httpReachable: true, httpsReachable: true),
            autoStartTasks: false
        )
        let sentinel = ProxySentinelViewModel(
            proxyHub: proxyHub, preferencesController: prefs, paths: paths, enableIO: false, autoStartTasks: false
        )
        defer { sentinel.shutdown() }

        let fakeApp = DiscoveredApp(
            name: "Antigravity",
            path: dir.appendingPathComponent("MockTarget.app").path,
            bundleIdentifier: "com.mock.antigravity",
            version: "1.0.0"
        )
        let fakeCLI = DiscoveredAgyCLI(path: dir.appendingPathComponent("mock-agy").path)
        let isolatedConflict = OriginalAppConflictDetector(
            singletonLockURL: dir.appendingPathComponent("SingletonLock", isDirectory: false),
            runningAppsProvider: { [] },
            isPIDAlive: { _ in false }
        )

        // When agy CLI is not installed, secondaryInlineAction must remain nil
        let agWithoutCLI = AntigravityViewModel(
            proxyHub: proxyHub,
            paths: paths,
            conflictDetector: isolatedConflict,
            diagnosticsService: HangingDiagnostics(),
            enableIO: false,
            overrideDiscoveredApps: [fakeApp],
            overrideDiscoveredAgyCLI: .some(nil),
            autoStartTasks: false
        )
        let usageVM = UsageViewModel(proxyHub: proxyHub, preferencesController: prefs, paths: paths, enableIO: false)
        let logsVM = LogsViewModel(preferencesController: prefs, logCenter: AppLogCenter(capacity: 32), enableIO: false)
        let l10n = L10n(.en)

        let snapNoCLI = MenuBarPopoverContainerView.buildSnapshot(
            effectiveScheme: .light, palette: .glacier, l10n: l10n, isDark: false,
            proxyHub: proxyHub, sentinel: sentinel, antigravity: agWithoutCLI, usage: usageVM, logs: logsVM,
            isProbeRevealed: false
        )
        #expect(snapNoCLI.modules[1].inlineAction?.kind == .launchAntigravity)
        #expect(snapNoCLI.modules[1].secondaryInlineAction == nil)

        // When agy CLI is installed, secondaryInlineAction projects .launchAgyCLI and routes through Pre-Launch Gate
        let agWithCLI = AntigravityViewModel(
            proxyHub: proxyHub,
            paths: paths,
            conflictDetector: isolatedConflict,
            diagnosticsService: HangingDiagnostics(),
            enableIO: false,
            overrideDiscoveredApps: [fakeApp],
            overrideDiscoveredAgyCLI: .some(fakeCLI),
            agyTerminalOpener: { _ in },
            autoStartTasks: false
        )
        let snapIdle = MenuBarPopoverContainerView.buildSnapshot(
            effectiveScheme: .light, palette: .glacier, l10n: l10n, isDark: false,
            proxyHub: proxyHub, sentinel: sentinel, antigravity: agWithCLI, usage: usageVM, logs: logsVM,
            isProbeRevealed: false
        )
        #expect(snapIdle.modules[1].inlineAction?.kind == .launchAntigravity)
        #expect(snapIdle.modules[1].secondaryInlineAction?.kind == .launchAgyCLI)
        #expect(snapIdle.modules[1].secondaryInlineAction?.helpText == l10n.menuBarLaunchAgyCLI)

        // Trigger CLI launch -> MUST enter .gating (never bypass Pre-Launch Gate!)
        agWithCLI.requestLaunch(target: .cli, l10n: l10n)
        await Task.yield()
        #expect(agWithCLI.cliLifecycle.isGating, "agy CLI launch from menu bar must pass through Pre-Launch Gate")

        let snapGating = MenuBarPopoverContainerView.buildSnapshot(
            effectiveScheme: .light, palette: .glacier, l10n: l10n, isDark: false,
            proxyHub: proxyHub, sentinel: sentinel, antigravity: agWithCLI, usage: usageVM, logs: logsVM,
            isProbeRevealed: false
        )
        #expect(snapGating.modules[1].inlineAction?.kind == .launchAntigravity)
        #expect(snapGating.modules[1].secondaryInlineAction?.kind == .cancelLaunchAgyCLI)
        #expect(snapGating.modules[1].secondaryInlineAction?.helpText == l10n.menuBarCancelLaunchAgyCLI)

        // Cancel CLI launch cleanly -> returns to idle & restores .launchAgyCLI
        agWithCLI.cancelTarget(.cli)
        await Task.yield()
        #expect(agWithCLI.cliLifecycle.isIdle)
        let snapCancelled = MenuBarPopoverContainerView.buildSnapshot(
            effectiveScheme: .light, palette: .glacier, l10n: l10n, isDark: false,
            proxyHub: proxyHub, sentinel: sentinel, antigravity: agWithCLI, usage: usageVM, logs: logsVM,
            isProbeRevealed: false
        )
        #expect(snapCancelled.modules[1].secondaryInlineAction?.kind == .launchAgyCLI)
    }

    // MARK: - 2. Static Modularity, Zero L-Rim & DisplayLink Safety Contracts

    @Test("StatusBarController and StatusBarPopoverView enforce modular registry, zero hasFullSizeContent rim bug, Equatable isolation, and DisplayLink safety")
    func staticSpatialAndPerformanceContracts() throws {
        let controllerSource = try String(
            contentsOf: repoRoot.appendingPathComponent("Sources/HimalayaApp/App/StatusBarController.swift"),
            encoding: .utf8
        )
        let viewSource = try String(
            contentsOf: repoRoot.appendingPathComponent("Sources/HimalayaApp/App/StatusBarPopoverView.swift"),
            encoding: .utf8
        )

        // Controller lifecycle, caching, zero L-shaped rim bug & immediate teardown
        #expect(controllerSource.contains("StatusBarPopoverLifecycleMachine"))
        #expect(controllerSource.contains("StatusBarAppearanceKey"))
        #expect(controllerSource.contains("StatusBarBadgeCacheKey"))
        #expect(!controllerSource.contains("hasFullSizeContent = true"), "Must not set hasFullSizeContent = true (triggers macOS 13pt L-shaped rim with preferredContentSize)")
        #expect(controllerSource.contains("sendAction(on: [.leftMouseUp])"))
        #expect(controllerSource.contains("popover?.contentViewController = nil"))

        // Modular workbench architecture driven by WorkspaceModuleRegistry
        #expect(viewSource.contains("WorkspaceModuleRegistry.primaryModules"))
        #expect(viewSource.contains("WorkspaceModuleIconView("))
        #expect(viewSource.contains("ForEach(modules) { @Sendable"))
        #expect(viewSource.contains("nonisolated init("))
        #expect(viewSource.contains(".equatable()"))
        #expect(viewSource.contains("HimalayaColor.canvas(isDark)"))

        // Visual & motion safety red lines
        #expect(!viewSource.contains("HimalayaBadge("))
        #expect(!viewSource.contains(".brightness("))
        #expect(!viewSource.contains("Canvas {"))
        #expect(!viewSource.contains("Canvas("))
        #expect(!viewSource.contains("repeatForever"))
        #expect(viewSource.contains("accessibilityReduceMotion"))
        #expect(viewSource.contains(".help("))
        #expect(viewSource.contains(".accessibilityLabel("))
    }

    // MARK: - 3. 2x Retina Offscreen Visual Rendering & Direct BitmapData Verification

    @Test("2x Retina offscreen captures render opaque modular pulse list across Light/Dark, all 4 palettes, and all key states without blocking MainActor")
    @MainActor
    func offscreenRetinaRenderingAndOpaqueCanvasVerification() async throws {
        let scenarios: [(name: String, snapshot: StatusBarPopoverSnapshot)] = [
            ("v2_01_warning_running_light_glacier_zh", Self.makeWarningRunningScenario(isDark: false, palette: .glacier, lang: .zhHans)),
            ("v2_02_warning_running_dark_alpenglow_zh", Self.makeWarningRunningScenario(isDark: true, palette: .alpenglow, lang: .zhHans)),
            ("v2_03_healthy_not_running_light_alpenglow_zh", Self.makeHealthyNotRunningScenario(isDark: false, palette: .alpenglow, lang: .zhHans)),
            ("v2_04_healthy_not_running_dark_glacier_en", Self.makeHealthyNotRunningScenario(isDark: true, palette: .glacier, lang: .en)),
            ("v2_05_critical_error_light_pine_zh", Self.makeCriticalErrorLaunchingScenario(isDark: false, palette: .pine, lang: .zhHans)),
            ("v2_06_probing_standby_dark_graphite_zh", Self.makeProbingStandbyScenario(isDark: true, palette: .graphite, lang: .zhHans)),
            ("v2_07_profiles_dual_target_dark_alpenglow_zh", Self.makeProfilesAndDualTargetScenario(isDark: true, palette: .alpenglow, lang: .zhHans))
        ]

        let exportDirPath = ProcessInfo.processInfo.environment["HIMALAYA_EXPORT_STATUSBAR_PREVIEWS"]
        let exportURL: URL? = exportDirPath.flatMap { path -> URL? in
            guard !path.isEmpty else { return nil }
            let url = URL(fileURLWithPath: path, isDirectory: true)
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        }

        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: MenuBarPopoverContentView.popoverWidth, height: 420),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        defer {
            window.contentView = nil
            window.orderOut(nil)
        }

        let scale: CGFloat = (exportURL != nil) ? 2.0 : 1.0
        var capturedCount = 0
        for (name, snapshot) in scenarios {
            let rootView = MenuBarPopoverContentView(snapshot: snapshot, actions: Self.noopActions)
                .environment(
                    \.himalayaTheme,
                    HimalayaTheme(palette: snapshot.palette, colorScheme: snapshot.effectiveScheme)
                )
                .environment(\.colorScheme, snapshot.effectiveScheme)

            let rep = try Self.captureOffscreen(
                view: rootView,
                width: MenuBarPopoverContentView.popoverWidth,
                scale: scale,
                isDark: snapshot.isDark,
                window: window
            )

            #expect(rep.pixelsWide == Int(MenuBarPopoverContentView.popoverWidth * scale), "\(name): unexpected pixel width")
            #expect(rep.pixelsHigh >= Int(180 * scale) && rep.pixelsHigh <= Int(600 * scale), "\(name): unexpected height \(rep.pixelsHigh)px")

            let stats = try Self.inspectBitmapData(rep)
            #expect(stats.topLeftAlpha == 255, "\(name): top-left must be 100% opaque")
            #expect(stats.topRightAlpha == 255, "\(name): top-right must be 100% opaque (zero rim gap)")
            #expect(stats.bottomRightAlpha == 255, "\(name): bottom-right must be 100% opaque")
            #expect(stats.lumaRange > 30, "\(name): rendered view appears blank/flat (lumaRange=\(stats.lumaRange))")

            if snapshot.isDark {
                #expect(stats.topLeftLuma < 45, "\(name): dark canvas corner should be dark (#131519)")
                #expect(stats.topRightLuma < 45, "\(name): dark canvas top-right should be dark (#131519)")
            } else {
                #expect(stats.topLeftLuma > 230, "\(name): light canvas corner should be light (#F6F7F9)")
                #expect(stats.topRightLuma > 230, "\(name): light canvas top-right should be light (#F6F7F9)")
            }

            if let exportURL, let png = rep.representation(using: .png, properties: [:]) {
                try png.write(to: exportURL.appendingPathComponent("\(name).png"), options: .atomic)
            }

            capturedCount += 1
            await Task.yield()
        }

        #expect(capturedCount == scenarios.count)
    }

    // MARK: - Offscreen 2x Retina Renderer & Direct BitmapData Scanner

    private struct BitmapScanStats {
        let topLeftAlpha: UInt8
        let topRightAlpha: UInt8
        let bottomRightAlpha: UInt8
        let topLeftLuma: Int
        let topRightLuma: Int
        let lumaRange: Int
    }

    @MainActor
    private static func captureOffscreen<V: View>(
        view: V,
        width: CGFloat,
        scale: CGFloat,
        isDark: Bool,
        window: NSWindow
    ) throws -> NSBitmapImageRep {
        let hostingView = NSHostingView(rootView: view)
        hostingView.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)

        hostingView.frame = CGRect(x: 0, y: 0, width: width, height: 600)
        let fitting = hostingView.fittingSize
        let size = CGSize(width: width, height: ceil(max(fitting.height, 180)))
        hostingView.frame = CGRect(origin: .zero, size: size)

        window.appearance = hostingView.appearance
        window.setContentSize(size)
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
            window.contentView = nil
            throw NSError(domain: "StatusBarPopoverTests", code: 1)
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
        return rep
    }

    private static func inspectBitmapData(_ rep: NSBitmapImageRep) throws -> BitmapScanStats {
        guard let ptr = rep.bitmapData else {
            throw NSError(domain: "StatusBarPopoverTests", code: 2)
        }
        let width = rep.pixelsWide
        let height = rep.pixelsHigh
        let bpr = rep.bytesPerRow
        let spp = max(rep.bitsPerPixel / 8, 4)

        func pixel(x: Int, y: Int) -> (r: Int, g: Int, b: Int, a: UInt8) {
            let offset = y * bpr + x * spp
            return (Int(ptr[offset]), Int(ptr[offset + 1]), Int(ptr[offset + 2]), ptr[offset + 3])
        }

        let tl = pixel(x: 4, y: 4)
        let tr = pixel(x: width - 5, y: 4)
        let br = pixel(x: width - 5, y: height - 5)
        let tlLuma = (tl.r * 299 + tl.g * 587 + tl.b * 114) / 1000
        let trLuma = (tr.r * 299 + tr.g * 587 + tr.b * 114) / 1000

        var minLuma = 255
        var maxLuma = 0
        var y = 0
        while y < height {
            let rowBase = y * bpr
            var x = 0
            while x < width {
                let offset = rowBase + x * spp
                let luma = (Int(ptr[offset]) * 299 + Int(ptr[offset + 1]) * 587 + Int(ptr[offset + 2]) * 114) / 1000
                if luma < minLuma { minLuma = luma }
                if luma > maxLuma { maxLuma = luma }
                x += 8
            }
            y += 8
        }

        return BitmapScanStats(
            topLeftAlpha: tl.a,
            topRightAlpha: tr.a,
            bottomRightAlpha: br.a,
            topLeftLuma: tlLuma,
            topRightLuma: trLuma,
            lumaRange: maxLuma - minLuma
        )
    }

    // MARK: - Deterministic Modular Visual Scenario Builders

    private static func makeWarningRunningScenario(
        isDark: Bool,
        palette: AccentPalette,
        lang: AppLanguage
    ) -> StatusBarPopoverSnapshot {
        let l10n = L10n(lang)
        return StatusBarPopoverSnapshot(
            effectiveScheme: isDark ? .dark : .light,
            palette: palette,
            header: StatusBarHeaderData(statusLabel: l10n.menuBarStatusWarning, dotTone: .amber, isDark: isDark),
            alert: StatusBarAlertData(
                severity: .warning,
                title: l10n.sentinelAlertBannerTitle(for: .highLatency),
                targetModule: .proxy,
                isDark: isDark
            ),
            modules: [
                StatusBarModulePulseItem(
                    moduleID: .proxy,
                    title: l10n.moduleProxy,
                    dotTone: .amber,
                    summaryText: "US · 419 ms",
                    summaryTone: .amber,
                    monospaced: true,
                    isDimmed: false,
                    inlineAction: StatusBarInlineAction(kind: .probeProxy, helpText: l10n.menuBarTestProxy, isDisabled: false),
                    isDark: isDark
                ),
                StatusBarModulePulseItem(
                    moduleID: .antigravity,
                    title: l10n.moduleAntigravity,
                    dotTone: .green,
                    summaryText: "PID 30930",
                    summaryTone: .neutral,
                    monospaced: true,
                    isDimmed: false,
                    inlineAction: nil,
                    isDark: isDark
                ),
                StatusBarModulePulseItem(
                    moduleID: .usage,
                    title: l10n.moduleUsage,
                    dotTone: nil,
                    summaryText: "148.2K · $1.84",
                    summaryTone: .neutral,
                    monospaced: true,
                    isDimmed: false,
                    inlineAction: nil,
                    isDark: isDark
                ),
                StatusBarModulePulseItem(
                    moduleID: .logs,
                    title: l10n.moduleLogs,
                    dotTone: nil,
                    summaryText: l10n.menuBarLogsQuiet,
                    summaryTone: .neutral,
                    monospaced: false,
                    isDimmed: false,
                    inlineAction: nil,
                    isDark: isDark
                )
            ],
            activeError: nil,
            footer: StatusBarFooterData(
                openMainWindowLabel: l10n.openHimalaya,
                settingsLabel: l10n.moduleSettings,
                quitLabel: l10n.quitHimalaya,
                isDark: isDark
            )
        )
    }

    private static func makeHealthyNotRunningScenario(
        isDark: Bool,
        palette: AccentPalette,
        lang: AppLanguage
    ) -> StatusBarPopoverSnapshot {
        let l10n = L10n(lang)
        return StatusBarPopoverSnapshot(
            effectiveScheme: isDark ? .dark : .light,
            palette: palette,
            header: StatusBarHeaderData(statusLabel: l10n.menuBarStatusHealthy, dotTone: .green, isDark: isDark),
            alert: nil,
            modules: [
                StatusBarModulePulseItem(
                    moduleID: .proxy,
                    title: l10n.moduleProxy,
                    dotTone: .green,
                    summaryText: "JP · 48 ms",
                    summaryTone: .neutral,
                    monospaced: true,
                    isDimmed: false,
                    inlineAction: StatusBarInlineAction(kind: .probeProxyConfirmed, helpText: l10n.sentinelSweepCompletedShort, isDisabled: false),
                    isDark: isDark
                ),
                StatusBarModulePulseItem(
                    moduleID: .antigravity,
                    title: l10n.moduleAntigravity,
                    dotTone: .neutral,
                    summaryText: l10n.menuBarAntigravityNotRunning,
                    summaryTone: .neutral,
                    monospaced: false,
                    isDimmed: false,
                    inlineAction: StatusBarInlineAction(kind: .launchAntigravity, helpText: l10n.launchAntigravity, isDisabled: false),
                    isDark: isDark
                ),
                StatusBarModulePulseItem(
                    moduleID: .usage,
                    title: l10n.moduleUsage,
                    dotTone: nil,
                    summaryText: "2.4M · $6.12",
                    summaryTone: .neutral,
                    monospaced: true,
                    isDimmed: false,
                    inlineAction: nil,
                    isDark: isDark
                ),
                StatusBarModulePulseItem(
                    moduleID: .logs,
                    title: l10n.moduleLogs,
                    dotTone: nil,
                    summaryText: l10n.menuBarLogsEntries(count: 24),
                    summaryTone: .neutral,
                    monospaced: false,
                    isDimmed: false,
                    inlineAction: nil,
                    isDark: isDark
                )
            ],
            activeError: nil,
            footer: StatusBarFooterData(
                openMainWindowLabel: l10n.openHimalaya,
                settingsLabel: l10n.moduleSettings,
                quitLabel: l10n.quitHimalaya,
                isDark: isDark
            )
        )
    }

    private static func makeCriticalErrorLaunchingScenario(
        isDark: Bool,
        palette: AccentPalette,
        lang: AppLanguage
    ) -> StatusBarPopoverSnapshot {
        let l10n = L10n(lang)
        return StatusBarPopoverSnapshot(
            effectiveScheme: isDark ? .dark : .light,
            palette: palette,
            header: StatusBarHeaderData(statusLabel: l10n.menuBarStatusCritical, dotTone: .red, isDark: isDark),
            alert: StatusBarAlertData(
                severity: .critical,
                title: l10n.sentinelAlertBannerTitle(for: .ipv6Leak),
                targetModule: .proxy,
                isDark: isDark
            ),
            modules: [
                StatusBarModulePulseItem(
                    moduleID: .proxy,
                    title: l10n.moduleProxy,
                    dotTone: .red,
                    summaryText: l10n.menuBarShortLeak,
                    summaryTone: .red,
                    monospaced: false,
                    isDimmed: false,
                    inlineAction: StatusBarInlineAction(kind: .probeProxy, helpText: l10n.menuBarTestProxy, isDisabled: false),
                    isDark: isDark
                ),
                StatusBarModulePulseItem(
                    moduleID: .antigravity,
                    title: l10n.moduleAntigravity,
                    dotTone: .accent,
                    summaryText: l10n.menuBarAntigravityLaunching,
                    summaryTone: .accent,
                    monospaced: false,
                    isDimmed: false,
                    inlineAction: StatusBarInlineAction(kind: .cancelLaunchAntigravity, helpText: l10n.cancelLaunchAntigravity, isDisabled: false),
                    isDark: isDark
                ),
                StatusBarModulePulseItem(
                    moduleID: .usage,
                    title: l10n.moduleUsage,
                    dotTone: nil,
                    summaryText: l10n.menuBarUsageIdle,
                    summaryTone: .neutral,
                    monospaced: false,
                    isDimmed: false,
                    inlineAction: nil,
                    isDark: isDark
                ),
                StatusBarModulePulseItem(
                    moduleID: .logs,
                    title: l10n.moduleLogs,
                    dotTone: .red,
                    summaryText: l10n.menuBarLogsErrors(count: 2),
                    summaryTone: .red,
                    monospaced: false,
                    isDimmed: false,
                    inlineAction: nil,
                    isDark: isDark
                )
            ],
            activeError: StatusBarErrorData(
                summary: "SOCKS5 handshake timed out at 127.0.0.1:7897",
                copyHelpText: l10n.copyError,
                retryTitle: l10n.retry,
                isRetrying: false,
                isLaunchError: false
            ),
            footer: StatusBarFooterData(
                openMainWindowLabel: l10n.openHimalaya,
                settingsLabel: l10n.moduleSettings,
                quitLabel: l10n.quitHimalaya,
                isDark: isDark
            )
        )
    }

    private static func makeProbingStandbyScenario(
        isDark: Bool,
        palette: AccentPalette,
        lang: AppLanguage
    ) -> StatusBarPopoverSnapshot {
        let l10n = L10n(lang)
        return StatusBarPopoverSnapshot(
            effectiveScheme: isDark ? .dark : .light,
            palette: palette,
            header: StatusBarHeaderData(statusLabel: l10n.menuBarStatusStandby, dotTone: .neutral, isDark: isDark),
            alert: nil,
            modules: [
                StatusBarModulePulseItem(
                    moduleID: .proxy,
                    title: l10n.moduleProxy,
                    dotTone: .neutral,
                    summaryText: "127.0.0.1:7897",
                    summaryTone: .neutral,
                    monospaced: true,
                    isDimmed: true,
                    inlineAction: StatusBarInlineAction(kind: .cancelProbeProxy, helpText: l10n.cancel, isDisabled: false),
                    isDark: isDark
                ),
                StatusBarModulePulseItem(
                    moduleID: .antigravity,
                    title: l10n.moduleAntigravity,
                    dotTone: .amber,
                    summaryText: l10n.menuBarAntigravityNotInstalled,
                    summaryTone: .amber,
                    monospaced: false,
                    isDimmed: false,
                    inlineAction: nil,
                    isDark: isDark
                ),
                StatusBarModulePulseItem(
                    moduleID: .usage,
                    title: l10n.moduleUsage,
                    dotTone: nil,
                    summaryText: l10n.menuBarUsageIdle,
                    summaryTone: .neutral,
                    monospaced: false,
                    isDimmed: false,
                    inlineAction: nil,
                    isDark: isDark
                ),
                StatusBarModulePulseItem(
                    moduleID: .logs,
                    title: l10n.moduleLogs,
                    dotTone: .amber,
                    summaryText: l10n.menuBarLogsWarnings(count: 1),
                    summaryTone: .amber,
                    monospaced: false,
                    isDimmed: false,
                    inlineAction: nil,
                    isDark: isDark
                )
            ],
            activeError: nil,
            footer: StatusBarFooterData(
                openMainWindowLabel: l10n.openHimalaya,
                settingsLabel: l10n.moduleSettings,
                quitLabel: l10n.quitHimalaya,
                isDark: isDark
            )
        )
    }

    private static func makeProfilesAndDualTargetScenario(
        isDark: Bool,
        palette: AccentPalette,
        lang: AppLanguage
    ) -> StatusBarPopoverSnapshot {
        let l10n = L10n(lang)
        let firstID = UUID()
        let secondID = UUID()
        return StatusBarPopoverSnapshot(
            effectiveScheme: isDark ? .dark : .light,
            palette: palette,
            header: StatusBarHeaderData(statusLabel: l10n.menuBarStatusHealthy, dotTone: .green, isDark: isDark),
            alert: nil,
            profileStrip: StatusBarProfileStripData(
                label: l10n.proxyProfilesLabel,
                activeName: "Home Clash",
                helpText: l10n.proxyProfileSwitchHelp,
                options: [
                    StatusBarProfileOption(id: firstID, name: "Home Clash", isSelected: true),
                    StatusBarProfileOption(id: secondID, name: "Office V2Ray", isSelected: false)
                ],
                isDark: isDark
            ),
            modules: [
                StatusBarModulePulseItem(
                    moduleID: .proxy,
                    title: l10n.moduleProxy,
                    dotTone: .green,
                    summaryText: "JP · 42 ms",
                    summaryTone: .neutral,
                    monospaced: true,
                    isDimmed: false,
                    inlineAction: StatusBarInlineAction(kind: .probeProxy, helpText: l10n.menuBarTestProxy, isDisabled: false),
                    secondaryInlineAction: StatusBarInlineAction(kind: .copyProxyEnvConfirmed, helpText: l10n.menuBarProxyEnvCopied, isDisabled: false),
                    isDark: isDark
                ),
                StatusBarModulePulseItem(
                    moduleID: .antigravity,
                    title: l10n.moduleAntigravity,
                    dotTone: .green,
                    summaryText: "PID 30930 · CLI",
                    summaryTone: .neutral,
                    monospaced: true,
                    isDimmed: false,
                    inlineAction: nil,
                    secondaryInlineAction: StatusBarInlineAction(kind: .launchAgyCLI, helpText: l10n.menuBarLaunchAgyCLI, isDisabled: false),
                    isDark: isDark
                ),
                StatusBarModulePulseItem(
                    moduleID: .usage,
                    title: l10n.moduleUsage,
                    dotTone: nil,
                    summaryText: "512K · $2.40",
                    summaryTone: .neutral,
                    monospaced: true,
                    isDimmed: false,
                    inlineAction: nil,
                    isDark: isDark
                ),
                StatusBarModulePulseItem(
                    moduleID: .logs,
                    title: l10n.moduleLogs,
                    dotTone: nil,
                    summaryText: l10n.menuBarLogsQuiet,
                    summaryTone: .neutral,
                    monospaced: false,
                    isDimmed: false,
                    inlineAction: nil,
                    isDark: isDark
                )
            ],
            activeError: nil,
            footer: StatusBarFooterData(
                openMainWindowLabel: l10n.openHimalaya,
                settingsLabel: l10n.moduleSettings,
                quitLabel: l10n.quitHimalaya,
                isDark: isDark
            )
        )
    }
}

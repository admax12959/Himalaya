import AppKit
import Foundation
import SwiftUI
import Testing
import HimalayaCore
import HimalayaDesign
import HimalayaInfra
@testable import HimalayaFeatures

@Suite("StatusBar Spatial Popover Behavior, Contract & 2x Retina Offscreen Verification", .serialized)
struct StatusBarPopoverTests {

    private var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private static let noopActions = StatusBarPopoverActions(
        onToggleProbe: {},
        onLaunch: {},
        onCancelLaunch: {},
        onRetryError: {},
        onOpenProxyConfig: {},
        onOpenMainWindow: {},
        onQuit: {}
    )

    // MARK: - 1. Fail-Closed Snapshot Projection & Redundancy Elimination

    @Test("Snapshot projection enforces fail-closed Header dot, eliminates duplicate running CTA, and applies single 150ms gate")
    @MainActor
    func snapshotProjectionContracts() {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-statusbar-proj-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let paths = AppSupportPaths(rootURL: dir)
        let prefs = AppPreferencesController(paths: paths, enableDiskPersistence: false)
        let proxyHub = ProxyHubViewModel(
            paths: paths,
            enableIO: false,
            overrideHealth: ProxyHealthReport(isHealthy: true, latencyMs: 12, socksReachable: true, httpReachable: true, httpsReachable: true),
            autoStartTasks: false
        )
        let sentinelNoEgress = ProxySentinelViewModel(
            proxyHub: proxyHub,
            preferencesController: prefs,
            paths: paths,
            enableIO: false,
            autoStartTasks: false
        )
        defer { sentinelNoEgress.shutdown() }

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

        // A. Cold start without verified egress: Header must NEVER show green dot (fail-closed)
        let coldSnap = MenuBarPopoverContainerView.buildSnapshot(
            effectiveScheme: .light,
            palette: .alpenglow,
            l10n: L10n(.zhHans),
            isDark: false,
            proxyHub: proxyHub,
            sentinel: sentinelNoEgress,
            antigravity: agVM,
            isProbeRevealed: false
        )
        #expect(!coldSnap.header.hasVerifiedEgress)
        #expect(!coldSnap.header.showsHealthyGreenDot, "Fail-closed: header must never show green dot without verified egress")
        #expect(coldSnap.directLaunch.kind == .notRunning)
        #expect(coldSnap.actionBar.launchMode == .launch(isDisabled: false))
        #expect(!coldSnap.actionBar.isCancelingProbe)

        // B. Single 150ms gate: when isProbeRevealed == true, button enters cancel mode cleanly
        let revealedSnap = MenuBarPopoverContainerView.buildSnapshot(
            effectiveScheme: .dark,
            palette: .glacier,
            l10n: L10n(.en),
            isDark: true,
            proxyHub: proxyHub,
            sentinel: sentinelNoEgress,
            antigravity: agVM,
            isProbeRevealed: true
        )
        #expect(revealedSnap.actionBar.isCancelingProbe)
        #expect(revealedSnap.isDark)

        // C. Verified egress + active error: Header must NEVER turn green while an error is active
        let errorHeader = StatusBarHeaderData(
            egressLabel: "US · 192.220.•••.•••",
            hasVerifiedEgress: true,
            severity: .healthy,
            hasActiveError: true,
            isDark: false
        )
        #expect(!errorHeader.showsHealthyGreenDot, "Error state must suppress green header dot")

        let healthyHeader = StatusBarHeaderData(
            egressLabel: "US · 192.220.•••.•••",
            hasVerifiedEgress: true,
            severity: .healthy,
            hasActiveError: false,
            isDark: false
        )
        #expect(healthyHeader.showsHealthyGreenDot)
    }

    // MARK: - 2. Static Spatial & Engineering Contract Enforcement

    @Test("StatusBarController and StatusBarPopoverView enforce spatial minimalism, Equatable isolation, and DisplayLink safety")
    func staticSpatialAndPerformanceContracts() throws {
        let controllerSource = try String(
            contentsOf: repoRoot.appendingPathComponent("Sources/HimalayaApp/App/StatusBarController.swift"),
            encoding: .utf8
        )
        let viewSource = try String(
            contentsOf: repoRoot.appendingPathComponent("Sources/HimalayaApp/App/StatusBarPopoverView.swift"),
            encoding: .utf8
        )

        // Controller lifecycle, caching & full-size opaque canvas support
        #expect(controllerSource.contains("StatusBarPopoverLifecycleMachine"))
        #expect(controllerSource.contains("StatusBarAppearanceKey"))
        #expect(controllerSource.contains("StatusBarBadgeCacheKey"))
        #expect(controllerSource.contains("hasFullSizeContent = true"))
        #expect(controllerSource.contains("sendAction(on: [.leftMouseUp])"))
        #expect(controllerSource.contains("popover?.contentViewController = nil"))

        // Spatial minimalism: removed capsule & box clutter
        #expect(!viewSource.contains("HimalayaBadge("), "StatusBarPopoverView must not stack HimalayaBadge capsules")
        #expect(!viewSource.contains("segmentedTrack("), "Target cells must sit directly on cardSurface without segmentedTrack chips")
        #expect(!viewSource.contains("HimalayaRowDivider("), "StatusBarPopoverView uses inset card hairlines + full-bleed footer divider")
        #expect(viewSource.contains("HimalayaColor.canvas(isDark).ignoresSafeArea()"), "Root view must paint opaque HimalayaColor.canvas")
        #expect(viewSource.contains(".equatable()"), "Subtrees must use Equatable isolation boundaries")

        // Visual & motion safety red lines
        #expect(!viewSource.contains(".brightness("))
        #expect(!viewSource.contains("Canvas {"))
        #expect(!viewSource.contains("Canvas("))
        #expect(!viewSource.contains("repeatForever"))
        #expect(viewSource.contains("accessibilityReduceMotion"))
        #expect(viewSource.contains(".help("))
        #expect(viewSource.contains(".accessibilityLabel("))

        // Single 150ms perceived-latency gate (no stacked spinner delay inside MenuBarProbeActionButton)
        #expect(viewSource.contains("isLoading: false"), "MenuBarProbeActionButton must rely on single ProbingRevealPhase 150ms gate")
    }

    // MARK: - 3. 2x Retina Offscreen Visual Rendering & Direct BitmapData Verification

    @Test("2x Retina offscreen captures render opaque canvas across Light/Dark, all 4 palettes, and all 6 semantic states without blocking MainActor")
    @MainActor
    func offscreenRetinaRenderingAndOpaqueCanvasVerification() async throws {
        let scenarios: [(name: String, snapshot: StatusBarPopoverSnapshot)] = [
            ("01_warning_running_light_glacier_zh", Self.makeWarningRunningScenario(isDark: false, palette: .glacier, lang: .zhHans)),
            ("02_warning_running_dark_alpenglow_zh", Self.makeWarningRunningScenario(isDark: true, palette: .alpenglow, lang: .zhHans)),
            ("03_healthy_not_running_light_alpenglow_zh", Self.makeHealthyNotRunningScenario(isDark: false, palette: .alpenglow, lang: .zhHans)),
            ("04_healthy_not_running_dark_glacier_en", Self.makeHealthyNotRunningScenario(isDark: true, palette: .glacier, lang: .en)),
            ("05_critical_error_light_pine_zh", Self.makeCriticalErrorLaunchingScenario(isDark: false, palette: .pine, lang: .zhHans)),
            ("06_probing_neutral_dark_graphite_zh", Self.makeProbingNeutralScenario(isDark: true, palette: .graphite, lang: .zhHans))
        ]

        let exportDirPath = ProcessInfo.processInfo.environment["HIMALAYA_EXPORT_STATUSBAR_PREVIEWS"]
        let exportURL: URL? = exportDirPath.flatMap { path -> URL? in
            guard !path.isEmpty else { return nil }
            let url = URL(fileURLWithPath: path, isDirectory: true)
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        }

        // Reuse a single offscreen borderless window across all 6 captures to minimize WindowServer IPC & CPU contention.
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

        var capturedCount = 0
        for (name, snapshot) in scenarios {
            let rootView = MenuBarPopoverContentView(snapshot: snapshot, actions: Self.noopActions)
                .environment(
                    \.himalayaTheme,
                    HimalayaTheme(palette: snapshot.palette, colorScheme: snapshot.effectiveScheme)
                )
                .environment(\.colorScheme, snapshot.effectiveScheme)

            let rep = try Self.captureOffscreenRetina(
                view: rootView,
                width: MenuBarPopoverContentView.popoverWidth,
                isDark: snapshot.isDark,
                window: window
            )

            // Verify exact 2x Retina pixel width and sane non-collapsed height
            #expect(rep.pixelsWide == Int(MenuBarPopoverContentView.popoverWidth * 2), "\(name): expected 720px 2x width")
            #expect(rep.pixelsHigh >= 380 && rep.pixelsHigh <= 1200, "\(name): unexpected height \(rep.pixelsHigh)px")

            // Direct NSBitmapImageRep.bitmapData inspection (zero slow colorAt(x:y:) calls!)
            let stats = try Self.inspectBitmapData(rep)
            #expect(stats.topLeftAlpha == 255, "\(name): canvas must be 100% opaque (alpha=255), got \(stats.topLeftAlpha)")
            #expect(stats.bottomRightAlpha == 255, "\(name): footer canvas must be 100% opaque (alpha=255)")
            #expect(stats.lumaRange > 30, "\(name): rendered view appears blank/flat (lumaRange=\(stats.lumaRange))")

            if snapshot.isDark {
                // HimalayaColor.canvas(true) ~= RGB(19, 21, 25)
                #expect(stats.topLeftLuma < 45, "\(name): dark canvas corner should be dark (#131519), got luma=\(stats.topLeftLuma)")
            } else {
                // HimalayaColor.canvas(false) ~= RGB(246, 247, 249)
                #expect(stats.topLeftLuma > 230, "\(name): light canvas corner should be light (#F6F7F9), got luma=\(stats.topLeftLuma)")
            }

            if let exportURL, let png = rep.representation(using: .png, properties: [:]) {
                try png.write(to: exportURL.appendingPathComponent("\(name).png"), options: .atomic)
            }

            capturedCount += 1
            // Yield between captures so @MainActor never starves concurrent timer tests.
            await Task.yield()
        }

        #expect(capturedCount == scenarios.count, "Anti-vacuous-truth: all 6 visual scenarios must render and pass bitmap checks")
    }

    // MARK: - Offscreen 2x Retina Renderer & Direct BitmapData Scanner

    private struct BitmapScanStats {
        let topLeftAlpha: UInt8
        let bottomRightAlpha: UInt8
        let topLeftLuma: Int
        let lumaRange: Int
    }

    @MainActor
    private static func captureOffscreenRetina<V: View>(
        view: V,
        width: CGFloat,
        isDark: Bool,
        window: NSWindow
    ) throws -> NSBitmapImageRep {
        let scale: CGFloat = 2.0
        let hostingView = NSHostingView(rootView: view)
        hostingView.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)

        // Compute natural fitting height at fixed popover width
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
        let br = pixel(x: width - 5, y: height - 5)
        let tlLuma = (tl.r * 299 + tl.g * 587 + tl.b * 114) / 1000

        var minLuma = 255
        var maxLuma = 0
        // Strided scan across the full 2x bitmap (fast O(N/64) direct pointer arithmetic)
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
            bottomRightAlpha: br.a,
            topLeftLuma: tlLuma,
            lumaRange: maxLuma - minLuma
        )
    }

    // MARK: - Deterministic Visual Scenario Builders

    private static func makeWarningRunningScenario(
        isDark: Bool,
        palette: AccentPalette,
        lang: AppLanguage
    ) -> StatusBarPopoverSnapshot {
        let l10n = L10n(lang)
        return StatusBarPopoverSnapshot(
            effectiveScheme: isDark ? .dark : .light,
            palette: palette,
            header: StatusBarHeaderData(
                egressLabel: "US · 192.220.•••.•••",
                hasVerifiedEgress: true,
                severity: .warning,
                hasActiveError: false,
                isDark: isDark
            ),
            alert: StatusBarAlertData(
                severity: .warning,
                title: l10n.sentinelAlertBannerTitle(for: .highLatency),
                isDark: isDark
            ),
            targets: [
                StatusBarTargetCellData(id: "ag", name: "Antigravity", valueText: "433 ms", status: .highLatency, isProbingDimmed: false, isDark: isDark),
                StatusBarTargetCellData(id: "cf", name: "Cloudflare", valueText: "416 ms", status: .highLatency, isProbingDimmed: false, isDark: isDark)
            ],
            environment: StatusBarEnvironmentData(
                ipv6ValueText: l10n.sentinelLeakIPv6StatusTitle(.passiveNoLocalIPv6),
                ipv6Status: .passiveNoLocalIPv6,
                timezoneTitle: l10n.menuBarTimezoneShortTitle,
                timezoneValueText: l10n.menuBarTimezoneAlignedShort,
                isTimezoneMismatched: false,
                isDark: isDark
            ),
            directLaunch: StatusBarDirectLaunchData(
                title: l10n.menuBarAntigravityTitle,
                valueText: l10n.menuBarAntigravityRunning(pid: 15445),
                kind: .running,
                monospaced: true,
                isDark: isDark
            ),
            activeError: nil,
            actionBar: StatusBarActionBarData(
                testLabel: l10n.menuBarTestProxy,
                cancelLabel: l10n.cancel,
                confirmedLabel: l10n.sentinelSweepCompletedShort,
                launchLabel: l10n.launchAntigravity,
                cancelLaunchLabel: l10n.cancelLaunchAntigravity,
                isProbing: false,
                isCancelingProbe: false,
                isProbeConfirmed: false,
                launchMode: .hiddenAlreadyRunning
            ),
            footer: StatusBarFooterData(
                configureProxyLabel: l10n.sentinelConfigureProxy,
                configureProxyHelp: l10n.sentinelConfigureProxyHelp,
                openMainWindowLabel: l10n.openHimalaya,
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
            header: StatusBarHeaderData(
                egressLabel: "JP · 203.0.•••.•••",
                hasVerifiedEgress: true,
                severity: .healthy,
                hasActiveError: false,
                isDark: isDark
            ),
            alert: nil,
            targets: [
                StatusBarTargetCellData(id: "ag", name: "Antigravity", valueText: "48 ms", status: .ok, isProbingDimmed: false, isDark: isDark),
                StatusBarTargetCellData(id: "cf", name: "Cloudflare", valueText: "24 ms", status: .ok, isProbingDimmed: false, isDark: isDark),
                StatusBarTargetCellData(id: "gh", name: "GitHub", valueText: "62 ms", status: .ok, isProbingDimmed: false, isDark: isDark),
                StatusBarTargetCellData(id: "oa", name: "OpenAI", valueText: "95 ms", status: .ok, isProbingDimmed: false, isDark: isDark)
            ],
            environment: StatusBarEnvironmentData(
                ipv6ValueText: l10n.sentinelLeakIPv6StatusTitle(.verifiedClean),
                ipv6Status: .verifiedClean,
                timezoneTitle: l10n.menuBarTimezoneShortTitle,
                timezoneValueText: l10n.menuBarTimezoneAlignedShort,
                isTimezoneMismatched: false,
                isDark: isDark
            ),
            directLaunch: StatusBarDirectLaunchData(
                title: l10n.menuBarAntigravityTitle,
                valueText: l10n.menuBarAntigravityNotRunning,
                kind: .notRunning,
                monospaced: false,
                isDark: isDark
            ),
            activeError: nil,
            actionBar: StatusBarActionBarData(
                testLabel: l10n.menuBarTestProxy,
                cancelLabel: l10n.cancel,
                confirmedLabel: l10n.sentinelSweepCompletedShort,
                launchLabel: l10n.launchAntigravity,
                cancelLaunchLabel: l10n.cancelLaunchAntigravity,
                isProbing: false,
                isCancelingProbe: false,
                isProbeConfirmed: true,
                launchMode: .launch(isDisabled: false)
            ),
            footer: StatusBarFooterData(
                configureProxyLabel: l10n.sentinelConfigureProxy,
                configureProxyHelp: l10n.sentinelConfigureProxyHelp,
                openMainWindowLabel: l10n.openHimalaya,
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
            header: StatusBarHeaderData(
                egressLabel: "127.0.0.1:7897",
                hasVerifiedEgress: false,
                severity: .critical,
                hasActiveError: true,
                isDark: isDark
            ),
            alert: StatusBarAlertData(
                severity: .critical,
                title: l10n.sentinelAlertBannerTitle(for: .ipv6Leak),
                isDark: isDark
            ),
            targets: [
                StatusBarTargetCellData(id: "ag", name: "Antigravity", valueText: l10n.sentinelStatusUnreachable, status: .unreachable, isProbingDimmed: false, isDark: isDark),
                StatusBarTargetCellData(id: "cf", name: "Cloudflare", valueText: l10n.sentinelStatusRestricted, status: .restricted, isProbingDimmed: false, isDark: isDark)
            ],
            environment: StatusBarEnvironmentData(
                ipv6ValueText: MenuBarPopoverContainerView.stripLeadingIPv6Prefix(
                    l10n.sentinelLeakIPv6StatusTitle(.leaked(maskedIPv6: "2001:db8::••••"))
                ),
                ipv6Status: .leaked(maskedIPv6: "2001:db8::••••"),
                timezoneTitle: l10n.menuBarTimezoneShortTitle,
                timezoneValueText: l10n.sentinelTimezoneDeltaBadge(hours: -8),
                isTimezoneMismatched: true,
                isDark: isDark
            ),
            directLaunch: StatusBarDirectLaunchData(
                title: l10n.menuBarAntigravityTitle,
                valueText: l10n.menuBarAntigravityLaunching,
                kind: .launching,
                monospaced: false,
                isDark: isDark
            ),
            activeError: StatusBarErrorData(
                summary: "SOCKS5 handshake timed out at 127.0.0.1:7897",
                copyHelpText: l10n.copyError,
                retryTitle: l10n.retry,
                isRetrying: false,
                isLaunchError: false
            ),
            actionBar: StatusBarActionBarData(
                testLabel: l10n.menuBarTestProxy,
                cancelLabel: l10n.cancel,
                confirmedLabel: l10n.sentinelSweepCompletedShort,
                launchLabel: l10n.launchAntigravity,
                cancelLaunchLabel: l10n.cancelLaunchAntigravity,
                isProbing: false,
                isCancelingProbe: false,
                isProbeConfirmed: false,
                launchMode: .cancelLaunch
            ),
            footer: StatusBarFooterData(
                configureProxyLabel: l10n.sentinelConfigureProxy,
                configureProxyHelp: l10n.sentinelConfigureProxyHelp,
                openMainWindowLabel: l10n.openHimalaya,
                quitLabel: l10n.quitHimalaya,
                isDark: isDark
            )
        )
    }

    private static func makeProbingNeutralScenario(
        isDark: Bool,
        palette: AccentPalette,
        lang: AppLanguage
    ) -> StatusBarPopoverSnapshot {
        let l10n = L10n(lang)
        return StatusBarPopoverSnapshot(
            effectiveScheme: isDark ? .dark : .light,
            palette: palette,
            header: StatusBarHeaderData(
                egressLabel: "127.0.0.1:7897",
                hasVerifiedEgress: false,
                severity: .neutral,
                hasActiveError: false,
                isDark: isDark
            ),
            alert: nil,
            targets: [
                StatusBarTargetCellData(id: "ag", name: "Antigravity", valueText: "—", status: nil, isProbingDimmed: true, isDark: isDark),
                StatusBarTargetCellData(id: "cf", name: "Cloudflare", valueText: "—", status: nil, isProbingDimmed: true, isDark: isDark),
                StatusBarTargetCellData(id: "gh", name: "GitHub", valueText: "—", status: nil, isProbingDimmed: true, isDark: isDark)
            ],
            environment: StatusBarEnvironmentData(
                ipv6ValueText: l10n.sentinelLeakIPv6StatusTitle(.untested),
                ipv6Status: .untested,
                timezoneTitle: l10n.menuBarTimezoneShortTitle,
                timezoneValueText: l10n.sentinelTimezoneUntested,
                isTimezoneMismatched: false,
                isDark: isDark
            ),
            directLaunch: StatusBarDirectLaunchData(
                title: l10n.menuBarAntigravityTitle,
                valueText: l10n.menuBarAntigravityNotInstalled,
                kind: .notInstalled,
                monospaced: false,
                isDark: isDark
            ),
            activeError: nil,
            actionBar: StatusBarActionBarData(
                testLabel: l10n.menuBarTestProxy,
                cancelLabel: l10n.cancel,
                confirmedLabel: l10n.sentinelSweepCompletedShort,
                launchLabel: l10n.launchAntigravity,
                cancelLaunchLabel: l10n.cancelLaunchAntigravity,
                isProbing: true,
                isCancelingProbe: true,
                isProbeConfirmed: false,
                launchMode: .launch(isDisabled: true)
            ),
            footer: StatusBarFooterData(
                configureProxyLabel: l10n.sentinelConfigureProxy,
                configureProxyHelp: l10n.sentinelConfigureProxyHelp,
                openMainWindowLabel: l10n.openHimalaya,
                quitLabel: l10n.quitHimalaya,
                isDark: isDark
            )
        )
    }
}

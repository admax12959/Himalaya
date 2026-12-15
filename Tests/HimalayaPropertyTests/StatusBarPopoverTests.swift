import AppKit
import Foundation
import SwiftUI
import Testing
import HimalayaCore
import HimalayaDesign
import HimalayaInfra
@testable import HimalayaFeatures

private final class StatusBarNoopActivityAsserter: SystemActivityAsserting {
    @MainActor func updateActivity(mode: SystemActivityAssertionMode, reason: String) {}
}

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

    @Test("Multi-slot Compute projects aggregate summary + clickable per-slot rows into StatusBarPopoverSnapshot and renders cleanly offscreen")
    @MainActor
    func multiSlotComputeMenuBarProjectionAndOffscreenRender() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-statusbar-multislot-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let paths = AppSupportPaths(rootURL: dir)
        let prefs = AppPreferencesController(paths: paths, enableDiskPersistence: false)
        let proxyHub = ProxyHubViewModel(
            paths: paths,
            enableIO: false,
            overrideHealth: ProxyHealthReport(isHealthy: true, latencyMs: 18, socksReachable: true, httpReachable: true, httpsReachable: true),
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
        let agVM = AntigravityViewModel(proxyHub: proxyHub, paths: paths, enableIO: false, overrideDiscoveredApps: [])
        let usageVM = UsageViewModel(proxyHub: proxyHub, preferencesController: prefs, paths: paths, enableIO: false)
        let logsVM = LogsViewModel(preferencesController: prefs, logCenter: AppLogCenter(capacity: 32), enableIO: false)

        let acctA = ComputeAccountSummary(id: "acct-a", email: "alice@example.com", isActive: true, isExpired: false, lastKnownBalanceCU: 92.4, lastSyncedAt: Date())
        let acctB = ComputeAccountSummary(id: "acct-b", email: "bob@example.com", isActive: false, isExpired: false, lastKnownBalanceCU: 48.6, lastSyncedAt: Date())
        let backend = MockComputeBackendService(accounts: [acctA, acctB], simulatedDelayMs: 2)
        let computeVM = ComputeViewModel(
            proxyHub: proxyHub,
            backend: backend,
            paths: paths,
            logCenter: AppLogCenter(capacity: 32),
            enableIO: false,
            l10nProvider: { L10n(.zhHans) },
            activityController: StatusBarNoopActivityAsserter()
        )
        await computeVM.bootstrapIfNeeded()

        // Slot 1 running LLM on Account A
        let slot1 = computeVM.selectedSlot
        computeVM.setMountDrive(false, for: slot1.id)
        computeVM.setCloudflareEnabled(false, for: slot1.id)
        computeVM.requestStartRun(for: slot1.id)
        for _ in 0..<100 {
            if slot1.pipelineMachine.isRunning && slot1.tunnelMachine.isSSHConnected { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(slot1.pipelineMachine.isRunning)

        // Slot 2 armed sniper Notebook on Account B
        let slot2 = try computeVM.createSlot(recipe: .notebook, accountID: "acct-b", select: true).get()
        var sniperCfg = computeVM.sniperScheduleConfig
        sniperCfg.schedule = SniperWindowSchedule(startMinute: 0, endMinute: 60, recurrence: .daily)!
        computeVM.updateSniperScheduleConfig(sniperCfg)
        let noon = computeVM.calendar.date(bySettingHour: 12, minute: 0, second: 0, of: Date())!
        computeVM.clockProvider = { noon }
        computeVM.startWindowedSniper(for: slot2.id)
        #expect(slot2.sniperMachine.state.isArmed)

        // Slot 3 idle (selected) -> menu bar MUST still report aggregate running + sniping (never false "Idle"!)
        _ = try computeVM.createSlot(recipe: .comfyui, accountID: "acct-b", select: true).get()
        let snap = MenuBarPopoverContainerView.buildSnapshot(
            effectiveScheme: .dark,
            palette: .glacier,
            l10n: L10n(.zhHans),
            isDark: true,
            proxyHub: proxyHub,
            sentinel: sentinel,
            antigravity: agVM,
            usage: usageVM,
            logs: logsVM,
            compute: computeVM,
            isProbeRevealed: false
        )

        let computeRow = try #require(snap.modules.first(where: { $0.moduleID == .compute }))
        #expect(computeRow.dotTone == .green)
        #expect(computeRow.summaryText.contains("1"))
        #expect(snap.computeSlots.count == 2, "Expected 2 active/armed per-slot rows in menu bar popover")
        let hasSlot1 = snap.computeSlots.contains { $0.slotID == slot1.id && $0.accountBadge == "A" }
        let hasSlot2 = snap.computeSlots.contains { $0.slotID == slot2.id && $0.accountBadge == "B" }
        #expect(hasSlot1)
        #expect(hasSlot2)

        // Render offscreen and confirm opaque dark canvas without clipping or height explosion
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: MenuBarPopoverContentView.popoverWidth, height: 500),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        defer { window.contentView = nil; window.orderOut(nil) }
        let rootView = MenuBarPopoverContentView(snapshot: snap, actions: Self.noopActions)
            .environment(\.himalayaTheme, HimalayaTheme(palette: snap.palette, colorScheme: snap.effectiveScheme))
            .environment(\.colorScheme, snap.effectiveScheme)
        let rep = try Self.captureOffscreen(view: rootView, width: MenuBarPopoverContentView.popoverWidth, scale: 1.0, isDark: true, window: window)
        #expect(rep.pixelsWide == Int(MenuBarPopoverContentView.popoverWidth))
        #expect(rep.pixelsHigh >= 220 && rep.pixelsHigh <= 600)
        let stats = try Self.inspectBitmapData(rep)
        #expect(stats.topLeftAlpha == 255 && stats.topRightAlpha == 255 && stats.lumaRange > 30)

        await computeVM.shutdownLocalSubprocessesOnAppTerminate()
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

        // Wave B2 P0-5: Single telemetry-free menuBarSummary read inside buildSnapshot (zero 3Hz rebuild storms, zero liveBilledCostCU in buildSnapshot)
        let codeLines = viewSource.components(separatedBy: .newlines).filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
        let codeOnly = codeLines.joined(separator: "\n")
        let menuBarSummaryReads = codeOnly.components(separatedBy: ".menuBarSummary").count - 1
        #expect(menuBarSummaryReads == 1, "StatusBarPopoverView must read .menuBarSummary AT MOST ONCE per snapshot build (found \(menuBarSummaryReads))")
        #expect(!codeOnly.contains("targetSlot.telemetry.liveBilledCostCU"), "buildComputeRow must NOT read 1Hz telemetry.liveBilledCostCU directly (isolate in StatusBarComputeLiveCostLeaf)")
        #expect(viewSource.contains("private struct StatusBarComputeLiveCostLeaf: View"), "Single-slot 1Hz live cost must be isolated in pure leaf StatusBarComputeLiveCostLeaf")
    }

    @Test("Wave B2 MenuBar Compute slot rows deduplicate GPU names, distinguish .stopping copy, and render +N overflow indicator for >4 slots")
    @MainActor
    func waveB2MenuBarGPUDedupStoppingLabelAndOverflow() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-statusbar-waveb2-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let paths = AppSupportPaths(rootURL: dir)
        let prefs = AppPreferencesController(paths: paths, enableDiskPersistence: false)
        let proxyHub = ProxyHubViewModel(
            paths: paths,
            enableIO: false,
            overrideHealth: ProxyHealthReport(isHealthy: true, latencyMs: 14, socksReachable: true, httpReachable: true, httpsReachable: true),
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
        let agVM = AntigravityViewModel(proxyHub: proxyHub, paths: paths, enableIO: false, overrideDiscoveredApps: [])
        let usageVM = UsageViewModel(proxyHub: proxyHub, preferencesController: prefs, paths: paths, enableIO: false)
        let logsVM = LogsViewModel(preferencesController: prefs, logCenter: AppLogCenter(capacity: 32), enableIO: false)

        let acctA = ComputeAccountSummary(id: "acct-a", email: "alice@example.com", isActive: true, isExpired: false, lastKnownBalanceCU: 120.0, lastSyncedAt: Date())
        let acctB = ComputeAccountSummary(id: "acct-b", email: "bob@example.com", isActive: false, isExpired: false, lastKnownBalanceCU: 80.0, lastSyncedAt: Date())
        let backend = MockComputeBackendService(accounts: [acctA, acctB], simulatedDelayMs: 2)
        let computeVM = ComputeViewModel(
            proxyHub: proxyHub,
            backend: backend,
            paths: paths,
            logCenter: AppLogCenter(capacity: 32),
            enableIO: false,
            l10nProvider: { L10n(.zhHans) },
            activityController: StatusBarNoopActivityAsserter()
        )
        await computeVM.bootstrapIfNeeded()

        // Create 6 active/armed/stopping slots:
        // Slot 1: Running LLM on A100 (Account A) -> then enter .stopping via stopBarrier
        let slot1 = computeVM.selectedSlot
        computeVM.setMountDrive(false, for: slot1.id)
        computeVM.setCloudflareEnabled(false, for: slot1.id)
        computeVM.requestStartRun(for: slot1.id)
        for _ in 0..<250 {
            if slot1.pipelineMachine.isRunning && slot1.tunnelMachine.isSSHConnected { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(slot1.pipelineMachine.isRunning)
        let slot1Endpoint = try #require(slot1.pipelineMachine.activeEndpoint)
        let stopBarrier = AsyncTestBarrier()
        await backend.setStopBarrier(stopBarrier, forEndpoint: slot1Endpoint)
        computeVM.stopSlot(slot1.id, token: UserReleaseToken(source: .stopConfirmationSheet, endpoint: slot1Endpoint), reason: .manualStop)
        for _ in 0..<250 {
            if slot1.coordinatorPhase == .stopping { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let enteredStopping = (slot1.coordinatorPhase == .stopping)

        // Slots 2..6: Armed sniper slots (including Notebook T4 to verify GPU dedup)
        var sniperCfg = computeVM.sniperScheduleConfig
        sniperCfg.schedule = SniperWindowSchedule(startMinute: 0, endMinute: 60, recurrence: .daily)!
        computeVM.updateSniperScheduleConfig(sniperCfg)
        let noon = computeVM.calendar.date(bySettingHour: 12, minute: 0, second: 0, of: Date())!
        computeVM.clockProvider = { noon }

        let nbSlot = try computeVM.createSlot(recipe: .notebook, accountID: "acct-b", select: true).get()
        computeVM.selectAccelerator(.t4, for: nbSlot.id)
        computeVM.startWindowedSniper(for: nbSlot.id)
        for idx in 0..<4 {
            let extra = try computeVM.createSlot(recipe: idx.isMultiple(of: 2) ? .comfyui : .llm, accountID: "acct-b", select: true).get()
            computeVM.startWindowedSniper(for: extra.id)
        }

        let l10n = L10n(.zhHans)
        let snap = MenuBarPopoverContainerView.buildSnapshot(
            effectiveScheme: .dark,
            palette: .alpenglow,
            l10n: l10n,
            isDark: true,
            proxyHub: proxyHub,
            sentinel: sentinel,
            antigravity: agVM,
            usage: usageVM,
            logs: logsVM,
            compute: computeVM,
            isProbeRevealed: false
        )

        // Release barrier & tear down VM immediately once immutable `snap` is captured so assertion failures never leak `stopBarrier`.
        await stopBarrier.open()
        await computeVM.shutdownLocalSubprocessesOnAppTerminate()

        #expect(enteredStopping, "Slot 1 must enter .stopping state under stopBarrier")

        // 0. Header summary MUST exclude `.stopping` from running count (0 running, 1 stopping, 5 sniping)
        let computeHeaderRow = try #require(snap.modules.first(where: { $0.moduleID == .compute }))
        #expect(computeHeaderRow.summaryText == l10n.menuBarComputeMultiSlotSummary(running: 0, stopping: 1, sniper: 5, parked: 0, totalRateCU: 0))
        #expect(!computeHeaderRow.summaryText.contains("运行"), "Stopping slot must NOT be counted as running: \(computeHeaderRow.summaryText)")

        // 1. Overflow cap at 4 visible + "+2" overflow row
        #expect(snap.computeSlots.count == 4, "Menu bar sub-list must cap at 4 rows and surface +N overflow")
        #expect(snap.computeSlotsOverflowCount == 2, "6 active slots minus 4 visible must produce overflowCount == 2")
        #expect(snap.computeSlotsOverflowLabel == l10n.menuBarComputeSlotsOverflow(count: 2))

        // 2. Stopping slot displays distinct stopping label (NEVER starting!)
        let stoppingRow = try #require(snap.computeSlots.first(where: { $0.slotID == slot1.id }))
        #expect(stoppingRow.metaText == l10n.computeSlotMetaStopping)
        #expect(stoppingRow.metaText != l10n.computeSlotMetaStarting)

        // 3. Sniper Notebook T4 row does NOT repeat "T4" in right-side metaText
        let nbRow = try #require(snap.computeSlots.first(where: { $0.slotID == nbSlot.id }))
        #expect(nbRow.label.contains("T4"))
        #expect(nbRow.metaText == l10n.menuBarComputeSlotMetaSniping)
        #expect(!nbRow.metaText.contains("T4"), "Menu bar slot row must NOT repeat GPU name T4 in metaText")

        // 4. Offscreen render with +2 overflow row succeeds cleanly
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: MenuBarPopoverContentView.popoverWidth, height: 560),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        defer { window.contentView = nil; window.orderOut(nil) }
        let rootView = MenuBarPopoverContentView(snapshot: snap, actions: Self.noopActions)
            .environment(\.himalayaTheme, HimalayaTheme(palette: snap.palette, colorScheme: snap.effectiveScheme))
            .environment(\.colorScheme, snap.effectiveScheme)
        let rep = try Self.captureOffscreen(view: rootView, width: MenuBarPopoverContentView.popoverWidth, scale: 1.0, isDark: true, window: window)
        #expect(rep.pixelsWide == Int(MenuBarPopoverContentView.popoverWidth))
        #expect(rep.pixelsHigh >= 260 && rep.pixelsHigh <= 640)
    }

    @Test("Wave B2 Round 2: Pure stopping multi-slot summary never reports running or 0 parked, and non-412 red failed slots show localized failure copy instead of port")
    @MainActor
    func waveB2MenuBarPureStoppingAndNon412FailedSlotLabels() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-statusbar-b2r2-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let paths = AppSupportPaths(rootURL: dir)
        let prefs = AppPreferencesController(paths: paths, enableDiskPersistence: false)
        let proxyHub = ProxyHubViewModel(
            paths: paths,
            enableIO: false,
            overrideHealth: ProxyHealthReport(isHealthy: true, latencyMs: 12, socksReachable: true, httpReachable: true, httpsReachable: true),
            autoStartTasks: false
        )
        let sentinel = ProxySentinelViewModel(proxyHub: proxyHub, preferencesController: prefs, paths: paths, enableIO: false, autoStartTasks: false)
        defer { sentinel.shutdown() }
        let agVM = AntigravityViewModel(proxyHub: proxyHub, paths: paths, enableIO: false, overrideDiscoveredApps: [])
        let usageVM = UsageViewModel(proxyHub: proxyHub, preferencesController: prefs, paths: paths, enableIO: false)
        let logsVM = LogsViewModel(preferencesController: prefs, logCenter: AppLogCenter(capacity: 32), enableIO: false)

        let acctA = ComputeAccountSummary(id: "acct-a", email: "a@example.com", isActive: true, isExpired: false, lastKnownBalanceCU: 100.0, lastSyncedAt: Date())
        let acctB = ComputeAccountSummary(id: "acct-b", email: "b@example.com", isActive: false, isExpired: false, lastKnownBalanceCU: 90.0, lastSyncedAt: Date())
        let backend = MockComputeBackendService(accounts: [acctA, acctB], simulatedDelayMs: 2)
        let computeVM = ComputeViewModel(
            proxyHub: proxyHub,
            backend: backend,
            paths: paths,
            logCenter: AppLogCenter(capacity: 32),
            enableIO: false,
            l10nProvider: { L10n(.zhHans) },
            activityController: StatusBarNoopActivityAsserter()
        )
        await computeVM.bootstrapIfNeeded()

        // Start 2 slots (A and B) then pause BOTH in `.stopping` via AsyncTestBarriers
        let slot1 = computeVM.selectedSlot
        computeVM.selectRecipe(.notebook, for: slot1.id)
        computeVM.setMountDrive(false, for: slot1.id)
        computeVM.setCloudflareEnabled(false, for: slot1.id)
        computeVM.requestStartRun(for: slot1.id)

        let slot2 = try computeVM.createSlot(recipe: .notebook, accountID: "acct-b", select: false).get()
        computeVM.setMountDrive(false, for: slot2.id)
        computeVM.setCloudflareEnabled(false, for: slot2.id)
        computeVM.requestStartRun(for: slot2.id)

        for _ in 0..<250 {
            if slot1.pipelineMachine.isRunning && slot2.pipelineMachine.isRunning { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let ep1 = try #require(slot1.pipelineMachine.activeEndpoint)
        let ep2 = try #require(slot2.pipelineMachine.activeEndpoint)
        let barrier1 = AsyncTestBarrier()
        let barrier2 = AsyncTestBarrier()
        await backend.setStopBarrier(barrier1, forEndpoint: ep1)
        await backend.setStopBarrier(barrier2, forEndpoint: ep2)

        computeVM.stopSlot(slot1.id, token: UserReleaseToken(source: .stopConfirmationSheet, endpoint: ep1), reason: .manualStop)
        computeVM.stopSlot(slot2.id, token: UserReleaseToken(source: .stopConfirmationSheet, endpoint: ep2), reason: .manualStop)

        for _ in 0..<250 {
            if slot1.coordinatorPhase == .stopping && slot2.coordinatorPhase == .stopping { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let bothStopping = (slot1.coordinatorPhase == .stopping && slot2.coordinatorPhase == .stopping)

        // Slot 3: non-412 allocation failure (red dot, NOT 412)
        let slot3 = try computeVM.createSlot(recipe: .notebook, accountID: "acct-b", select: true).get()
        computeVM.setMountDrive(false, for: slot3.id)
        computeVM.setCloudflareEnabled(false, for: slot3.id)
        await backend.setAllocateErrorQueue([.backendFailure(code: "503_unavailable")], forAccount: "acct-b")
        computeVM.requestStartRun(for: slot3.id)
        for _ in 0..<250 {
            if case .failed = slot3.pipelineMachine.state { break }
            try await Task.sleep(for: .milliseconds(20))
        }

        let l10n = L10n(.zhHans)
        let snap = MenuBarPopoverContainerView.buildSnapshot(
            effectiveScheme: .dark,
            palette: .alpenglow,
            l10n: l10n,
            isDark: true,
            proxyHub: proxyHub,
            sentinel: sentinel,
            antigravity: agVM,
            usage: usageVM,
            logs: logsVM,
            compute: computeVM,
            isProbeRevealed: false
        )

        // Release barriers & tear down immediately after capturing immutable snapshot
        await barrier1.open()
        await barrier2.open()
        await computeVM.shutdownLocalSubprocessesOnAppTerminate()

        #expect(bothStopping, "Both slots must reach .stopping simultaneously")

        // 1. Pure stopping summary MUST show "2 停止中", NEVER "运行" and NEVER "0 停泊"
        let computeRow = try #require(snap.modules.first(where: { $0.moduleID == .compute }))
        #expect(computeRow.summaryText == "2 停止中", "Pure stopping summary got: \(computeRow.summaryText)")
        #expect(!computeRow.summaryText.contains("运行"))
        #expect(!computeRow.summaryText.contains("0 停泊"))

        // 2. Non-412 red failed slot MUST display localized failed label (NEVER unlistening ":port")
        let failedRow = try #require(snap.computeSlots.first(where: { $0.slotID == slot3.id }))
        #expect(failedRow.dotTone == .red)
        #expect(failedRow.metaText == l10n.menuBarComputeSlotMetaFailed)
        #expect(!failedRow.metaText.contains(":\(slot3.localPort)"), "Failed slot must not display unlistening port \(failedRow.metaText)")

        // 3. All 5 locales: zero-count fallback never produces "0 parked" / "0 停泊"
        for lang in [AppLanguage.en, .zhHans, .zhHant, .ja, .de] {
            let loc = L10n(lang)
            let zeroText = loc.menuBarComputeMultiSlotSummary(running: 0, stopping: 0, sniper: 0, parked: 0, totalRateCU: 0)
            #expect(zeroText == loc.menuBarComputeIdle)
            let pureStop = loc.menuBarComputeMultiSlotSummary(running: 0, stopping: 2, sniper: 0, parked: 0, totalRateCU: 0)
            #expect(!pureStop.contains("0"))
            #expect(pureStop.contains("2"))
        }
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
            ("v2_06_probing_standby_dark_graphite_zh", Self.makeProbingStandbyScenario(isDark: true, palette: .graphite, lang: .zhHans))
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

    @Test("Drive Audit Fix 2: StatusBarPopoverView surfaces .mountingDrive as amber awaiting-Drive (not starting) and distinguishes Drive timeout from deploy failure")
    @MainActor
    func statusBarSurfacesMountingDriveAndDriveTimedOutDistinctly() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-statusbar-drive-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let paths = AppSupportPaths(rootURL: dir)
        let prefs = AppPreferencesController(paths: paths, enableDiskPersistence: false)
        let proxyHub = ProxyHubViewModel(
            paths: paths, enableIO: false,
            overrideHealth: ProxyHealthReport(isHealthy: true, latencyMs: 12, socksReachable: true, httpReachable: true, httpsReachable: true),
            autoStartTasks: false
        )
        let sentinel = ProxySentinelViewModel(proxyHub: proxyHub, preferencesController: prefs, paths: paths, enableIO: false, autoStartTasks: false)
        defer { sentinel.shutdown() }
        let agVM = AntigravityViewModel(proxyHub: proxyHub, paths: paths, enableIO: false, overrideDiscoveredApps: [])
        let usageVM = UsageViewModel(proxyHub: proxyHub, preferencesController: prefs, paths: paths, enableIO: false)
        let logsVM = LogsViewModel(preferencesController: prefs, logCenter: AppLogCenter(capacity: 32), enableIO: false)

        let acct = ComputeAccountSummary(id: "acct-drive", email: "d@example.com", isActive: true, isExpired: false, lastKnownBalanceCU: 100.0, lastSyncedAt: Date())
        let backend = MockComputeBackendService(accounts: [acct], simulatedDelayMs: 2)
        let computeVM = ComputeViewModel(
            proxyHub: proxyHub, backend: backend, paths: paths, logCenter: AppLogCenter(capacity: 32),
            enableIO: false, l10nProvider: { L10n(.zhHans) }, activityController: StatusBarNoopActivityAsserter()
        )
        await computeVM.bootstrapIfNeeded()
        computeVM.selectRecipe(.comfyui)
        computeVM.setMountDrive(true)
        computeVM.requestStartRun()

        for _ in 0..<150 {
            if case .mountingDrive = computeVM.pipelineMachine.state,
               case .awaitingUserConsent = computeVM.driveConsentMachine.state { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        let l10n = L10n(.zhHans)
        let snapAwaiting = MenuBarPopoverContainerView.buildSnapshot(
            effectiveScheme: .dark, palette: .glacier, l10n: l10n, isDark: true,
            proxyHub: proxyHub, sentinel: sentinel, antigravity: agVM, usage: usageVM, logs: logsVM,
            compute: computeVM, isProbeRevealed: false
        )
        let awaitingRow = try #require(snapAwaiting.modules.first(where: { $0.moduleID == .compute }))
        #expect(awaitingRow.dotTone == .amber, ".mountingDrive(.awaitingUserConsent) must surface amber alert dot in menu bar")
        #expect(awaitingRow.summaryText.contains(l10n.menuBarComputeAwaitingDrive), "Expected Drive auth copy, got \(awaitingRow.summaryText)")
        #expect(!awaitingRow.summaryText.contains(l10n.menuBarComputeStarting), ".mountingDrive(.awaitingUserConsent) must not hide behind generic starting copy")
        #expect(computeVM.cachedSlotTabs.first?.isAwaitingDriveConsent == true, "Slot tab must flag awaiting Drive consent while in .awaitingUserConsent")

        // Transition into .verifyingMount -> menu bar & slot tab must switch out of amber "Drive auth needed" into verifying state!
        computeVM.applyDriveConsentEventForTesting(.userConfirmedConsent)
        let snapVerifying = MenuBarPopoverContainerView.buildSnapshot(
            effectiveScheme: .dark, palette: .glacier, l10n: l10n, isDark: true,
            proxyHub: proxyHub, sentinel: sentinel, antigravity: agVM, usage: usageVM, logs: logsVM,
            compute: computeVM, isProbeRevealed: false
        )
        let verifyingRow = try #require(snapVerifying.modules.first(where: { $0.moduleID == .compute }))
        #expect(verifyingRow.dotTone == .accent, ".mountingDrive(.verifyingMount) must use accent tone instead of amber auth-needed alert")
        #expect(verifyingRow.summaryText.contains(l10n.computeDriveVerifyingBadge), "Expected verifying copy, got \(verifyingRow.summaryText)")
        #expect(!verifyingRow.summaryText.contains(l10n.menuBarComputeAwaitingDrive), ".verifyingMount must not falsely report awaiting Drive auth")
        #expect(computeVM.cachedSlotTabs.first?.isAwaitingDriveConsent == false, "Slot tab must not report awaiting Drive auth while verifying")

        // Fail verification back to .linkExpired, then trigger Drive timeout -> menu bar must distinguish Drive timeout from generic deployment failure
        computeVM.applyDriveConsentEventForTesting(.mountVerificationCompleted(generation: computeVM.driveConsentMachine.activeGeneration, hasFuseDriveInProcMounts: false, hasMyDriveDirectory: false))
        computeVM.applyDriveConsentEventForTesting(.countdownExpired(generation: computeVM.driveConsentMachine.activeGeneration))
        for _ in 0..<150 {
            if case .workloadFailed(_, _, .driveMountTimedOut, _) = computeVM.pipelineMachine.state { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        let snapTimedOut = MenuBarPopoverContainerView.buildSnapshot(
            effectiveScheme: .dark, palette: .glacier, l10n: l10n, isDark: true,
            proxyHub: proxyHub, sentinel: sentinel, antigravity: agVM, usage: usageVM, logs: logsVM,
            compute: computeVM, isProbeRevealed: false
        )
        let timedOutRow = try #require(snapTimedOut.modules.first(where: { $0.moduleID == .compute }))
        #expect(timedOutRow.dotTone == .amber)
        #expect(timedOutRow.summaryText.contains(l10n.menuBarComputeDriveTimedOut), "Expected Drive timed out copy, got \(timedOutRow.summaryText)")
        #expect(!timedOutRow.summaryText.contains(l10n.menuBarComputeWorkloadFailed), "Drive timeout must not misreport deployment failure")

        await computeVM.shutdownLocalSubprocessesOnAppTerminate()
    }
}

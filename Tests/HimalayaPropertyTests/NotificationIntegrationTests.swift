import Foundation
import HimalayaCore
import HimalayaFeatures
import HimalayaInfra
import os
import Testing

@Suite("Proactive Notifications Runtime & Coordinator Integration Tests")
struct NotificationIntegrationTests {

    private final class MockNotificationService: NotificationDelivering, Sendable {
        private struct State: Sendable {
            var authStatus: NativeNotificationAuthStatus
            var grantAuthorization: Bool
            var requestAuthorizationCalls: Int = 0
            var authorizationStatusCalls: Int = 0
            var deliveredPayloads: [NativeNotificationPayload] = []
            var navigationHandler: (@MainActor @Sendable (String) -> Void)? = nil
        }

        private let state: OSAllocatedUnfairLock<State>

        init(
            authStatus: NativeNotificationAuthStatus = .authorized,
            grantAuthorization: Bool = true
        ) {
            self.state = OSAllocatedUnfairLock(
                initialState: State(authStatus: authStatus, grantAuthorization: grantAuthorization)
            )
        }

        func authorizationStatus() async -> NativeNotificationAuthStatus {
            state.withLock { box in
                box.authorizationStatusCalls += 1
                return box.authStatus
            }
        }

        func requestAuthorization() async -> Bool {
            state.withLock { box in
                box.requestAuthorizationCalls += 1
                return box.grantAuthorization
            }
        }

        func deliver(_ payload: NativeNotificationPayload) async {
            state.withLock { box in
                box.deliveredPayloads.append(payload)
            }
        }

        func setModuleNavigationHandler(_ handler: (@MainActor @Sendable (String) -> Void)?) {
            state.withLock { box in
                box.navigationHandler = handler
            }
        }

        func simulateUserClick(targetModuleRawValue: String) async {
            let handler = state.withLock { $0.navigationHandler }
            await MainActor.run {
                handler?(targetModuleRawValue)
            }
        }

        var deliveredPayloads: [NativeNotificationPayload] {
            state.withLock { $0.deliveredPayloads }
        }

        var requestAuthorizationCalls: Int {
            state.withLock { $0.requestAuthorizationCalls }
        }

        var authorizationStatusCalls: Int {
            state.withLock { $0.authorizationStatusCalls }
        }
    }

    @MainActor
    private final class CoordinatorTestState {
        var frontmostOnProxy: Bool = false
        var nowUptime: TimeInterval = 1_000
        var navigatedModules: [WorkspaceModuleID] = []
    }

    private static func makeSnapshot(
        severity: ProxySentinelSeverity,
        cause: ProxyAlertCause? = nil,
        wakeGrace: Bool = false
    ) -> ProxySentinelAlertSnapshot {
        ProxySentinelAlertSnapshot(
            severity: severity,
            primaryCause: cause,
            activeCauses: cause.map { [$0] } ?? [],
            menuBarShortTag: nil,
            consecutiveFailureCount: severity == .critical ? 2 : 0,
            isWakeGraceActive: wakeGrace
        )
    }

    @Test("LiveNativeNotificationService safely degrades to no-op outside .app bundle without crashing")
    func verifyLiveNativeNotificationServiceNonBundleSafety() async {
        #expect(!LiveNativeNotificationService.isRunningInAppBundle())

        let service = LiveNativeNotificationService()
        let status = await service.authorizationStatus()
        #expect(status == .unavailable)

        let granted = await service.requestAuthorization()
        #expect(!granted)

        service.setModuleNavigationHandler { _ in }
        await service.deliver(
            NativeNotificationPayload(
                identifier: "test.nonbundle",
                title: "Test",
                body: "Non-bundle safe no-op",
                targetModuleRawValue: "proxy"
            )
        )
        service.setModuleNavigationHandler(nil)
    }

    @MainActor
    @Test("AppPreferencesController.applyNotificationsEnabled rolls back pessimistically when OS denies permission")
    func verifyPreferencesNotificationPermissionRollback() async {
        let prefs = AppPreferencesController(
            enableDiskPersistence: false,
            overridePreferences: AppPreferences(
                notificationsEnabled: false,
                notifyOnProxyAlerts: true,
                dailyUsageBudgetUSD: nil
            )
        )
        let deniedService = MockNotificationService(authStatus: .denied, grantAuthorization: false)
        let deniedResult = await prefs.applyNotificationsEnabled(
            true,
            using: deniedService,
            deniedMessage: "Denied by macOS"
        )
        #expect(!deniedResult)
        #expect(!prefs.notificationsEnabled)
        #expect(prefs.notificationAuthorizationError == "Denied by macOS")
        #expect(deniedService.requestAuthorizationCalls == 1)

        let grantedService = MockNotificationService(authStatus: .authorized, grantAuthorization: true)
        let grantedResult = await prefs.applyNotificationsEnabled(
            true,
            using: grantedService,
            deniedMessage: "Denied by macOS"
        )
        #expect(grantedResult)
        #expect(prefs.notificationsEnabled)
        #expect(prefs.notificationAuthorizationError == nil)

        // Sanitizes invalid daily budget values without persisting negatives/zero/NaN
        prefs.dailyUsageBudgetUSD = -3.0
        #expect(prefs.dailyUsageBudgetUSD == nil)
        prefs.dailyUsageBudgetUSD = 0
        #expect(prefs.dailyUsageBudgetUSD == nil)
        prefs.dailyUsageBudgetUSD = 6.5
        #expect(prefs.dailyUsageBudgetUSD == 6.5)

        let disableResult = await prefs.applyNotificationsEnabled(
            false,
            using: grantedService,
            deniedMessage: "Denied by macOS"
        )
        #expect(disableResult)
        #expect(!prefs.notificationsEnabled)
        #expect(prefs.notificationAuthorizationError == nil)
    }

    @MainActor
    @Test("AppNotificationCoordinator silently reconciles denied launch permission without prompting")
    func verifyLaunchReconciliationNeverPrompts() async {
        let prefs = AppPreferencesController(
            enableDiskPersistence: false,
            overridePreferences: AppPreferences(notificationsEnabled: true)
        )
        let deniedService = MockNotificationService(authStatus: .denied, grantAuthorization: false)
        let coordinator = AppNotificationCoordinator(
            preferencesController: prefs,
            notificationService: deniedService,
            l10nProvider: { L10n(.en) },
            isAppFrontmostOnProxyProvider: { false }
        )

        await coordinator.reconcileAuthorizationStatusOnLaunch()
        #expect(deniedService.authorizationStatusCalls == 1)
        #expect(deniedService.requestAuthorizationCalls == 0)
        #expect(!prefs.notificationsEnabled)
        #expect(prefs.notificationAuthorizationError == L10n(.en).settingsNotificationsDeniedSummary)
    }

    @MainActor
    @Test("AppNotificationCoordinator delivers edge-triggered proxy alerts, daily budget alerts & routes notification clicks")
    func verifyCoordinatorAlertDeliveryBudgetAndClickRouting() async {
        let prefs = AppPreferencesController(
            enableDiskPersistence: false,
            overridePreferences: AppPreferences(
                language: .en,
                notificationsEnabled: true,
                notifyOnProxyAlerts: true,
                dailyUsageBudgetUSD: 5.0
            )
        )
        let service = MockNotificationService(authStatus: .authorized, grantAuthorization: true)
        let testState = CoordinatorTestState()

        let coordinator = AppNotificationCoordinator(
            preferencesController: prefs,
            notificationService: service,
            l10nProvider: { L10n(.en) },
            isAppFrontmostOnProxyProvider: { testState.frontmostOnProxy },
            uptimeProvider: { testState.nowUptime }
        )

        coordinator.installModuleNavigationHandler { moduleID in
            testState.navigatedModules.append(moduleID)
        }

        // Prime baseline with healthy observation -> 0 deliveries
        coordinator.handleProxyAlertSnapshot(Self.makeSnapshot(severity: .healthy))
        await coordinator.flushPendingDeliveries()
        #expect(service.deliveredPayloads.isEmpty)

        // Critical outage edge -> delivers once
        testState.nowUptime = 1_050
        coordinator.handleProxyAlertSnapshot(Self.makeSnapshot(severity: .critical, cause: .proxyUnreachable))
        await coordinator.flushPendingDeliveries()
        #expect(service.deliveredPayloads.count == 1)
        #expect(service.deliveredPayloads.last?.title == L10n(.en).notifProxyOutageTitle)
        #expect(service.deliveredPayloads.last?.targetModuleRawValue == WorkspaceModuleID.proxy.rawValue)

        // Steady-state repeated outage -> 0 new deliveries
        testState.nowUptime = 1_100
        coordinator.handleProxyAlertSnapshot(Self.makeSnapshot(severity: .critical, cause: .proxyUnreachable))
        await coordinator.flushPendingDeliveries()
        #expect(service.deliveredPayloads.count == 1)

        // Distinct cause escalation (leak) -> delivers immediately
        testState.nowUptime = 1_120
        coordinator.handleProxyAlertSnapshot(Self.makeSnapshot(severity: .critical, cause: .dualPathLeak))
        await coordinator.flushPendingDeliveries()
        #expect(service.deliveredPayloads.count == 2)
        #expect(service.deliveredPayloads.last?.title == L10n(.en).notifProxyLeakTitle)

        // Recovery -> delivers once
        testState.nowUptime = 1_180
        coordinator.handleProxyAlertSnapshot(Self.makeSnapshot(severity: .healthy))
        await coordinator.flushPendingDeliveries()
        #expect(service.deliveredPayloads.count == 3)
        #expect(service.deliveredPayloads.last?.title == L10n(.en).notifProxyRecoveredTitle)

        // Foreground on Proxy suppresses critical notification
        testState.frontmostOnProxy = true
        testState.nowUptime = 2_500
        coordinator.handleProxyAlertSnapshot(Self.makeSnapshot(severity: .critical, cause: .egressBlockedRegion))
        await coordinator.flushPendingDeliveries()
        #expect(service.deliveredPayloads.count == 3)
        testState.frontmostOnProxy = false

        // Proxy config change resets policy baseline
        coordinator.handleProxyConfigChanged()
        #expect(!coordinator.policyMachine.isPrimed)

        // Daily usage budget: below threshold -> silent; crossed -> once per day; next day -> fires again
        let day1 = Date(timeIntervalSince1970: 1_765_065_600) // fixed reference timestamp
        let day2 = day1.addingTimeInterval(86_400)

        coordinator.handleUsageCostUpdated(todayCostUSD: 4.99, now: day1)
        await coordinator.flushPendingDeliveries()
        #expect(service.deliveredPayloads.count == 3)

        coordinator.handleUsageCostUpdated(todayCostUSD: 5.25, now: day1)
        await coordinator.flushPendingDeliveries()
        #expect(service.deliveredPayloads.count == 4)
        #expect(service.deliveredPayloads.last?.title == L10n(.en).notifUsageBudgetTitle)
        #expect(service.deliveredPayloads.last?.body.contains("$5.25") == true)
        #expect(service.deliveredPayloads.last?.body.contains("$5.00") == true)
        #expect(service.deliveredPayloads.last?.targetModuleRawValue == WorkspaceModuleID.usage.rawValue)

        // Same day repeat -> suppressed
        coordinator.handleUsageCostUpdated(todayCostUSD: 7.50, now: day1)
        await coordinator.flushPendingDeliveries()
        #expect(service.deliveredPayloads.count == 4)

        // Next day -> fires once
        coordinator.handleUsageCostUpdated(todayCostUSD: 5.10, now: day2)
        await coordinator.flushPendingDeliveries()
        #expect(service.deliveredPayloads.count == 5)

        // Click routing
        await service.simulateUserClick(targetModuleRawValue: "proxy")
        await service.simulateUserClick(targetModuleRawValue: "usage")
        #expect(testState.navigatedModules == [.proxy, .usage])

        coordinator.shutdown()
    }
}

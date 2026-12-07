import Foundation
import HimalayaCore
import HimalayaInfra

/// Coordinates proactive macOS system notifications for Proxy Sentinel critical alerts/recovery
/// and daily Usage budget thresholds with strict anti-storm FSM policies and pessimistic OS permissions.
@MainActor
public final class AppNotificationCoordinator {
    public private(set) var policyMachine: SentinelNotificationPolicyMachine
    public private(set) var budgetMachine: UsageBudgetAlertMachine

    private let preferencesController: AppPreferencesController
    private let notificationService: any NotificationDelivering
    private let l10nProvider: @MainActor () -> L10n
    private let isAppFrontmostOnProxyProvider: @MainActor () -> Bool
    private let uptimeProvider: @MainActor () -> TimeInterval

    private var authorizationTask: Task<Void, Never>?
    private var authorizationGeneration: UInt64 = 0
    private var activeDirectApplyCount: Int = 0
    private var pendingDeliveryTasks: [UInt64: Task<Void, Never>] = [:]
    private var deliverySequence: UInt64 = 0

    public init(
        preferencesController: AppPreferencesController,
        notificationService: any NotificationDelivering,
        l10nProvider: @escaping @MainActor () -> L10n,
        isAppFrontmostOnProxyProvider: @escaping @MainActor () -> Bool,
        uptimeProvider: @escaping @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        policyMachine: SentinelNotificationPolicyMachine = SentinelNotificationPolicyMachine(),
        budgetMachine: UsageBudgetAlertMachine = UsageBudgetAlertMachine()
    ) {
        self.preferencesController = preferencesController
        self.notificationService = notificationService
        self.l10nProvider = l10nProvider
        self.isAppFrontmostOnProxyProvider = isAppFrontmostOnProxyProvider
        self.uptimeProvider = uptimeProvider
        self.policyMachine = policyMachine
        self.budgetMachine = budgetMachine
    }

    public func shutdown() {
        authorizationGeneration &+= 1
        authorizationTask?.cancel()
        authorizationTask = nil
        for task in pendingDeliveryTasks.values { task.cancel() }
        pendingDeliveryTasks.removeAll()
        notificationService.setModuleNavigationHandler(nil)
    }

    /// Installs click-to-open-module routing so clicking a delivered notification activates Himalaya
    /// and navigates directly to `.proxy` or `.usage`.
    public func installModuleNavigationHandler(
        _ onOpenModule: @escaping @MainActor @Sendable (WorkspaceModuleID) -> Void
    ) {
        notificationService.setModuleNavigationHandler { rawValue in
            guard let moduleID = WorkspaceModuleID(rawValue: rawValue) else { return }
            onOpenModule(moduleID)
        }
    }

    /// Silently checks OS authorization status on launch ONLY when the user previously enabled
    /// notifications. Never prompts for OS permission during cold start.
    public func reconcileAuthorizationStatusOnLaunch() async {
        guard preferencesController.notificationsEnabled else { return }
        let status = await notificationService.authorizationStatus()
        if status == .denied {
            preferencesController.rollbackNotificationsPermissionDenied(
                message: l10nProvider().settingsNotificationsDeniedSummary
            )
        }
    }

    /// Handles toggle mutations from `AppPreferencesController.onNotificationsEnabledChanged`
    /// with pessimistic OS permission verification and rollback on denial.
    public func handleNotificationsToggleRequest(_ enabled: Bool) {
        guard activeDirectApplyCount == 0 else { return }
        authorizationGeneration &+= 1
        let generation = authorizationGeneration
        authorizationTask?.cancel()
        authorizationTask = nil

        guard enabled else {
            preferencesController.notificationAuthorizationError = nil
            return
        }

        let service = notificationService
        authorizationTask = Task { [weak self] in
            guard let self else { return }
            let granted = await service.requestAuthorization()
            guard !Task.isCancelled, self.authorizationGeneration == generation else { return }
            self.authorizationTask = nil
            if granted {
                self.preferencesController.notificationAuthorizationError = nil
            } else {
                self.preferencesController.rollbackNotificationsPermissionDenied(
                    message: self.l10nProvider().settingsNotificationsDeniedSummary
                )
            }
        }
    }

    /// Async entry point applying `notificationsEnabled` through `AppPreferencesController.applyNotificationsEnabled`.
    @discardableResult
    public func applyNotificationsToggle(_ enabled: Bool) async -> Bool {
        authorizationGeneration &+= 1
        authorizationTask?.cancel()
        authorizationTask = nil
        activeDirectApplyCount += 1
        defer { activeDirectApplyCount -= 1 }
        return await preferencesController.applyNotificationsEnabled(
            enabled,
            using: notificationService,
            deniedMessage: l10nProvider().settingsNotificationsDeniedSummary
        )
    }

    public func handleProxyAlertSnapshot(_ snapshot: ProxySentinelAlertSnapshot) {
        let decision = policyMachine.evaluate(
            snapshot: snapshot,
            notificationsEnabled: preferencesController.notificationsEnabled,
            notifyOnProxyAlerts: preferencesController.notifyOnProxyAlerts,
            isAppFrontmostOnProxy: isAppFrontmostOnProxyProvider(),
            nowUptime: uptimeProvider()
        )
        guard let payload = Self.makeProxyPayload(for: decision, l10n: l10nProvider()) else { return }
        enqueueDelivery(payload)
    }

    public func handleProxyConfigChanged() {
        policyMachine.reset()
    }

    public func handleUsageCostUpdated(todayCostUSD: Double, now: Date = Date()) {
        let dayKey = UsageBudgetAlertMachine.dayKey(for: now)
        let decision = budgetMachine.evaluate(
            enabled: preferencesController.notificationsEnabled,
            dailyBudgetUSD: preferencesController.dailyUsageBudgetUSD,
            todayCostUSD: todayCostUSD,
            dayKey: dayKey
        )
        guard case .notifyExceeded(let spentUSD, let budgetUSD) = decision else { return }
        let l10n = l10nProvider()
        let payload = NativeNotificationPayload(
            identifier: "himalaya.usage.budget.\(dayKey)",
            title: l10n.notifUsageBudgetTitle,
            body: l10n.notifUsageBudgetBody(
                spent: Self.formatUSD(spentUSD),
                budget: Self.formatUSD(budgetUSD)
            ),
            targetModuleRawValue: WorkspaceModuleID.usage.rawValue
        )
        enqueueDelivery(payload)
    }

    /// Awaits all currently queued notification delivery tasks (useful for deterministic testing).
    public func flushPendingDeliveries() async {
        let tasks = Array(pendingDeliveryTasks.values)
        for task in tasks {
            await task.value
        }
    }

    private func enqueueDelivery(_ payload: NativeNotificationPayload) {
        deliverySequence &+= 1
        let id = deliverySequence
        let service = notificationService
        pendingDeliveryTasks[id] = Task { [weak self] in
            await service.deliver(payload)
            self?.pendingDeliveryTasks.removeValue(forKey: id)
        }
    }

    private static func makeProxyPayload(
        for decision: SentinelNotificationDecision,
        l10n: L10n
    ) -> NativeNotificationPayload? {
        switch decision {
        case .none:
            return nil
        case .notifyCritical(let cause):
            switch cause {
            case .proxyOutage:
                return NativeNotificationPayload(
                    identifier: "himalaya.proxy.critical.outage",
                    title: l10n.notifProxyOutageTitle,
                    body: l10n.notifProxyOutageBody,
                    targetModuleRawValue: WorkspaceModuleID.proxy.rawValue
                )
            case .proxyLeak:
                return NativeNotificationPayload(
                    identifier: "himalaya.proxy.critical.leak",
                    title: l10n.notifProxyLeakTitle,
                    body: l10n.notifProxyLeakBody,
                    targetModuleRawValue: WorkspaceModuleID.proxy.rawValue
                )
            case .egressRegionBlocked:
                return NativeNotificationPayload(
                    identifier: "himalaya.proxy.critical.region",
                    title: l10n.notifProxyRegionBlockedTitle,
                    body: l10n.notifProxyRegionBlockedBody,
                    targetModuleRawValue: WorkspaceModuleID.proxy.rawValue
                )
            }
        case .notifyRecovered:
            return NativeNotificationPayload(
                identifier: "himalaya.proxy.recovered",
                title: l10n.notifProxyRecoveredTitle,
                body: l10n.notifProxyRecoveredBody,
                targetModuleRawValue: WorkspaceModuleID.proxy.rawValue
            )
        }
    }

    private static func formatUSD(_ amount: Double) -> String {
        String(format: "$%.2f", max(0, amount))
    }
}

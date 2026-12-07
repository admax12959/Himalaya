public import Foundation
import os
import UserNotifications

// MARK: - Notification Authorization & Delivery Abstractions

public enum NativeNotificationAuthStatus: String, Sendable, Equatable, Hashable {
    case unavailable
    case notDetermined
    case denied
    case authorized
}

public struct NativeNotificationPayload: Sendable, Equatable, Hashable {
    public let identifier: String
    public let title: String
    public let body: String
    public let targetModuleRawValue: String

    public init(
        identifier: String,
        title: String,
        body: String,
        targetModuleRawValue: String
    ) {
        self.identifier = identifier
        self.title = title
        self.body = body
        self.targetModuleRawValue = targetModuleRawValue
    }
}

public protocol NotificationDelivering: Sendable {
    func authorizationStatus() async -> NativeNotificationAuthStatus
    func requestAuthorization() async -> Bool
    func deliver(_ payload: NativeNotificationPayload) async
    func setModuleNavigationHandler(_ handler: (@MainActor @Sendable (String) -> Void)?)
}

/// Safe zero-side-effect implementation for tests, headless CLI commands, and non-bundle environments.
public struct NoopNotificationService: NotificationDelivering {
    public init() {}

    public func authorizationStatus() async -> NativeNotificationAuthStatus { .unavailable }
    public func requestAuthorization() async -> Bool { false }
    public func deliver(_ payload: NativeNotificationPayload) async {}
    public func setModuleNavigationHandler(_ handler: (@MainActor @Sendable (String) -> Void)?) {}
}

// MARK: - Live macOS UserNotifications Service (Strict .app Bundle Guarded)

/// Bundle-guarded wrapper around `UNUserNotificationCenter`.
///
/// Safety invariants:
/// - **Anti-Crash Bundle Guard**: Verifies `bundle.bundleURL.pathExtension.lowercased() == "app"` and
///   `bundle.bundleIdentifier != nil` before EVER invoking `UNUserNotificationCenter.current()`,
///   preventing Obj-C `NSInternalInconsistencyException` crashes in `swift test` and headless CLI runs.
/// - **Pessimistic Authorization**: Never requests notification authorization during `init` or cold start;
///   only requests permission when explicitly invoked by user action (`requestAuthorization()`).
public final class LiveNativeNotificationService: NotificationDelivering, Sendable {
    public static let targetModuleUserInfoKey = "himalaya.targetModule"
    public static let systemNotificationSettingsURL = URL(
        string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension"
    )

    private static let logger = Logger(subsystem: "dev.himalaya.infra", category: "NativeNotificationService")

    private let hasValidAppBundle: Bool
    private let delegateProxy: NotificationCenterDelegateProxy

    public static func isRunningInAppBundle(bundle: Bundle = .main) -> Bool {
        bundle.bundleURL.pathExtension.lowercased() == "app" && bundle.bundleIdentifier != nil
    }

    public init(bundle: Bundle = .main) {
        self.hasValidAppBundle = Self.isRunningInAppBundle(bundle: bundle)
        self.delegateProxy = NotificationCenterDelegateProxy()
    }

    public func authorizationStatus() async -> NativeNotificationAuthStatus {
        guard let center = resolvedCenter() else { return .unavailable }
        return await withCheckedContinuation { continuation in
            center.getNotificationSettings { settings in
                let mapped: NativeNotificationAuthStatus = switch settings.authorizationStatus {
                case .authorized, .provisional:
                    .authorized
                case .denied:
                    .denied
                case .notDetermined:
                    .notDetermined
                @unknown default:
                    .unavailable
                }
                continuation.resume(returning: mapped)
            }
        }
    }

    public func requestAuthorization() async -> Bool {
        guard let center = resolvedCenter() else { return false }
        return await withCheckedContinuation { continuation in
            center.requestAuthorization(options: [.alert, .sound]) { granted, error in
                if let error {
                    Self.logger.error(
                        "Notification authorization failed: \(error.localizedDescription, privacy: .public)"
                    )
                }
                continuation.resume(returning: granted && error == nil)
            }
        }
    }

    public func deliver(_ payload: NativeNotificationPayload) async {
        guard let center = resolvedCenter() else { return }
        let content = UNMutableNotificationContent()
        content.title = payload.title
        content.body = payload.body
        content.sound = .default
        content.userInfo = [Self.targetModuleUserInfoKey: payload.targetModuleRawValue]
        let request = UNNotificationRequest(
            identifier: payload.identifier,
            content: content,
            trigger: nil
        )
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            center.add(request) { error in
                if let error {
                    Self.logger.error(
                        "Failed delivering notification \(payload.identifier, privacy: .public): \(error.localizedDescription, privacy: .public)"
                    )
                }
                continuation.resume()
            }
        }
    }

    public func setModuleNavigationHandler(_ handler: (@MainActor @Sendable (String) -> Void)?) {
        delegateProxy.setNavigationHandler(handler)
        if handler != nil {
            _ = resolvedCenter()
        }
    }

    private func resolvedCenter() -> UNUserNotificationCenter? {
        guard hasValidAppBundle else { return nil }
        let center = UNUserNotificationCenter.current()
        delegateProxy.installIfNeeded(on: center)
        return center
    }
}

private final class NotificationCenterDelegateProxy: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    private struct State: Sendable {
        var delegateInstalled: Bool = false
        var navigationHandler: (@MainActor @Sendable (String) -> Void)? = nil
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func setNavigationHandler(_ handler: (@MainActor @Sendable (String) -> Void)?) {
        state.withLock { $0.navigationHandler = handler }
    }

    func installIfNeeded(on center: UNUserNotificationCenter) {
        let shouldInstall = state.withLock { box -> Bool in
            guard !box.delegateInstalled else { return false }
            box.delegateInstalled = true
            return true
        }
        if shouldInstall {
            center.delegate = self
        }
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let targetModule = response.notification.request.content.userInfo[
            LiveNativeNotificationService.targetModuleUserInfoKey
        ] as? String
        let handler = state.withLock { $0.navigationHandler }
        if let targetModule, !targetModule.isEmpty, let handler {
            Task { @MainActor in
                handler(targetModule)
            }
        }
        completionHandler()
    }
}

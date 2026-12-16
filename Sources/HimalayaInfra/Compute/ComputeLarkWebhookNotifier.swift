public import Foundation
public import HimalayaCore
import os

/// Asynchronous, deduplicated, bounded-retry multi-platform compute Webhook notifier
/// (Feishu/Lark, Discord, WeCom, DingTalk).
/// Credentials are fetched lazily from `ComputeSecretStore` (0600) and never logged or exposed.
public actor ComputeLarkWebhookNotifier {
    public typealias HTTPSender = @Sendable (URLRequest, HTTPProxyRoute) async throws -> HTTPByteResponse
    public typealias SecretProvider = @Sendable (ComputeSecretKey) async throws -> String?
    public typealias ProxyConfigProvider = @Sendable () -> ProxyConfig
    public typealias SleepProvider = @Sendable (UInt64) async throws -> Void

    private static let logger = Logger(subsystem: "dev.himalaya.infra", category: "ComputeLarkWebhookNotifier")
    public static let maxResponseBytes: Int64 = 64 * 1024
    public static let maxAttempts: Int = 3
    private static let maxDedupHistory: Int = 256

    private let secretProvider: SecretProvider
    private let proxyConfigProvider: ProxyConfigProvider
    private let httpSender: HTTPSender
    private let sleepProvider: SleepProvider
    private let clockProvider: @Sendable () -> Date

    private var deliveredKeys: Set<ColabLarkWebhookDedupKey> = []
    private var deliveredOrder: [ColabLarkWebhookDedupKey] = []

    public init(
        secretStore: ComputeSecretStore,
        proxyConfigProvider: @escaping ProxyConfigProvider
    ) {
        self.secretProvider = { key in
            try await secretStore.tokenAsync(for: key)
        }
        self.proxyConfigProvider = proxyConfigProvider
        self.httpSender = { request, route in
            try await ProxyAwareHTTPClient.fetchBytesLimited(
                request: request,
                route: route,
                allowedHosts: ColabWebhookProvider.allAllowedHosts,
                maxBytes: ComputeLarkWebhookNotifier.maxResponseBytes,
                requestTimeout: 10,
                resourceTimeout: 15
            )
        }
        self.sleepProvider = { nanos in
            try await Task.sleep(nanoseconds: nanos)
        }
        self.clockProvider = { Date() }
    }

    public init(
        secretProvider: @escaping SecretProvider,
        proxyConfigProvider: @escaping ProxyConfigProvider = { ProxyConfig() },
        httpSender: @escaping HTTPSender,
        sleepProvider: @escaping SleepProvider = { nanos in try await Task.sleep(nanoseconds: nanos) },
        clockProvider: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.secretProvider = secretProvider
        self.proxyConfigProvider = proxyConfigProvider
        self.httpSender = httpSender
        self.sleepProvider = sleepProvider
        self.clockProvider = clockProvider
    }

    public func send(
        event: ColabLarkWebhookEvent,
        config: ColabLarkWebhookConfig,
        bypassEnabledCheck: Bool = false
    ) async -> Result<Void, ColabLarkWebhookError> {
        if !bypassEnabledCheck {
            guard config.shouldNotify(eventKind: event.kind, wasAcquiredBySniper: event.wasAcquiredBySniper) else {
                return .success(())
            }
        }

        let dedupKey = event.dedupKey
        if event.kind != .test, deliveredKeys.contains(dedupKey) {
            return .success(())
        }

        let provider = config.provider
        let rawURL: String?
        let rawSecret: String?
        do {
            rawURL = try await secretProvider(.larkWebhookURL)
            rawSecret = provider.supportsSigningSecret ? (try await secretProvider(.larkWebhookSecret)) : nil
        } catch {
            return .failure(.networkFailed("Failed loading webhook credentials: \(error.localizedDescription)"))
        }

        guard let rawURL, !rawURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .failure(.missingWebhookURL)
        }

        let webhookURL: URL
        switch ColabLarkWebhookURLValidator.validate(rawURL, for: provider) {
        case .success(let url):
            webhookURL = url
        case .failure(let validationError):
            return .failure(validationError)
        }

        let route = resolveRoute(config: config)
        var lastError: ColabLarkWebhookError = .networkFailed("Unknown error")

        for attempt in 1...Self.maxAttempts {
            if Task.isCancelled {
                return .failure(.networkFailed("Cancelled"))
            }

            let timestampSeconds = Int64(clockProvider().timeIntervalSince1970.rounded(.down))
            let bodyData: Data
            do {
                bodyData = try ColabLarkWebhookPayloadBuilder.buildRequestBody(
                    event: event,
                    provider: provider,
                    secret: rawSecret,
                    timestampSeconds: timestampSeconds
                )
            } catch {
                return .failure(.networkFailed("Failed encoding webhook payload: \(error.localizedDescription)"))
            }

            let targetURL = ColabLarkWebhookPayloadBuilder.signedRequestURL(
                baseURL: webhookURL,
                provider: provider,
                secret: rawSecret,
                timestampSeconds: timestampSeconds
            )
            var request = URLRequest(url: targetURL)
            request.httpMethod = "POST"
            request.httpBody = bodyData
            request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
            request.setValue("Himalaya", forHTTPHeaderField: "User-Agent")

            do {
                let response = try await httpSender(request, route)
                switch ColabLarkWebhookPayloadBuilder.parseResponse(
                    statusCode: response.statusCode,
                    data: response.data,
                    provider: provider
                ) {
                case .success:
                    if event.kind != .test {
                        recordDelivered(dedupKey)
                    }
                    Self.logger.info("Compute webhook delivered (provider=\(provider.rawValue, privacy: .public), kind=\(event.kind.rawValue, privacy: .public), attempt=\(attempt, privacy: .public))")
                    return .success(())
                case .failure(let apiError):
                    lastError = apiError
                }
            } catch is CancellationError {
                return .failure(.networkFailed("Cancelled"))
            } catch {
                lastError = .networkFailed(error.localizedDescription)
            }

            guard lastError.isRetryable, attempt < Self.maxAttempts else {
                break
            }
            let backoffSeconds: UInt64 = attempt == 1 ? 1 : 2
            do {
                try await sleepProvider(backoffSeconds * 1_000_000_000)
            } catch {
                return .failure(.networkFailed("Cancelled"))
            }
        }

        Self.logger.warning("Compute webhook failed (provider=\(provider.rawValue, privacy: .public), kind=\(event.kind.rawValue, privacy: .public)): \(lastError.localizedDescription, privacy: .public)")
        return .failure(lastError)
    }

    public func hasDelivered(_ key: ColabLarkWebhookDedupKey) -> Bool {
        deliveredKeys.contains(key)
    }

    private func recordDelivered(_ key: ColabLarkWebhookDedupKey) {
        guard deliveredKeys.insert(key).inserted else { return }
        deliveredOrder.append(key)
        if deliveredOrder.count > Self.maxDedupHistory {
            let evicted = deliveredOrder.removeFirst()
            deliveredKeys.remove(evicted)
        }
    }

    private func resolveRoute(config: ColabLarkWebhookConfig) -> HTTPProxyRoute {
        switch config.proxyRoute {
        case .systemDirect:
            return .systemProxy
        case .followAppProxy:
            let proxy = proxyConfigProvider()
            return proxy.usesExternalProxy ? .appProxy(proxy, transport: .socks5) : .systemProxy
        }
    }
}

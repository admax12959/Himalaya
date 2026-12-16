public import Foundation
import CryptoKit

// MARK: - Multi-Platform Compute Webhook Configuration (Lark / Discord / WeCom / DingTalk)

public enum ColabWebhookProvider: String, Codable, CaseIterable, Sendable, Equatable, Hashable, Identifiable {
    case lark
    case discord
    case wecom
    case dingtalk

    public var id: String { rawValue }

    /// Whether the platform supports an optional HMAC-SHA256 signing secret.
    public var supportsSigningSecret: Bool {
        switch self {
        case .lark, .dingtalk: true
        case .discord, .wecom: false
        }
    }

    /// Strict official HTTPS host allowlist per platform (fail-closed SSRF defense).
    public var allowedHosts: Set<String> {
        switch self {
        case .lark:
            ["open.feishu.cn", "open.larksuite.com"]
        case .discord:
            ["discord.com", "discordapp.com", "ptb.discord.com", "canary.discord.com"]
        case .wecom:
            ["qyapi.weixin.qq.com"]
        case .dingtalk:
            ["oapi.dingtalk.com"]
        }
    }

    public static var allAllowedHosts: Set<String> {
        allCases.reduce(into: Set<String>()) { $0.formUnion($1.allowedHosts) }
    }
}

public enum ColabLarkWebhookProxyRoute: String, Codable, CaseIterable, Sendable, Equatable, Hashable, Identifiable {
    /// Follow macOS system proxy / direct network settings (recommended for Feishu China, WeCom, DingTalk & Lark).
    case systemDirect
    /// Strictly route through Himalaya's configured external proxy when enabled (recommended for Discord in restricted networks).
    case followAppProxy

    public var id: String { rawValue }
}

public struct ColabLarkWebhookConfig: Codable, Sendable, Equatable, Hashable {
    public var provider: ColabWebhookProvider
    public var enabled: Bool
    public var notifyOnSniperAcquire: Bool
    public var notifyOnManualAcquire: Bool
    public var notifyOnRuntimeReady: Bool
    public var notifyOnReclaim: Bool
    public var notifyOnError: Bool
    public var proxyRoute: ColabLarkWebhookProxyRoute

    public init(
        provider: ColabWebhookProvider = .lark,
        enabled: Bool = false,
        notifyOnSniperAcquire: Bool = true,
        notifyOnManualAcquire: Bool = false,
        notifyOnRuntimeReady: Bool = true,
        notifyOnReclaim: Bool = true,
        notifyOnError: Bool = true,
        proxyRoute: ColabLarkWebhookProxyRoute = .systemDirect
    ) {
        self.provider = provider
        self.enabled = enabled
        self.notifyOnSniperAcquire = notifyOnSniperAcquire
        self.notifyOnManualAcquire = notifyOnManualAcquire
        self.notifyOnRuntimeReady = notifyOnRuntimeReady
        self.notifyOnReclaim = notifyOnReclaim
        self.notifyOnError = notifyOnError
        self.proxyRoute = proxyRoute
    }

    private enum CodingKeys: String, CodingKey {
        case provider
        case enabled
        case notifyOnSniperAcquire
        case notifyOnManualAcquire
        case notifyOnRuntimeReady
        case notifyOnReclaim
        case notifyOnError
        case proxyRoute
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let rawProvider = try? c.decodeIfPresent(String.self, forKey: .provider),
           let parsedProvider = ColabWebhookProvider(rawValue: rawProvider) {
            self.provider = parsedProvider
        } else {
            self.provider = .lark
        }
        self.enabled = (try? c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? false
        self.notifyOnSniperAcquire = (try? c.decodeIfPresent(Bool.self, forKey: .notifyOnSniperAcquire)) ?? true
        self.notifyOnManualAcquire = (try? c.decodeIfPresent(Bool.self, forKey: .notifyOnManualAcquire)) ?? false
        self.notifyOnRuntimeReady = (try? c.decodeIfPresent(Bool.self, forKey: .notifyOnRuntimeReady)) ?? true
        self.notifyOnReclaim = (try? c.decodeIfPresent(Bool.self, forKey: .notifyOnReclaim)) ?? true
        self.notifyOnError = (try? c.decodeIfPresent(Bool.self, forKey: .notifyOnError)) ?? true
        if let rawRoute = try? c.decodeIfPresent(String.self, forKey: .proxyRoute),
           let parsed = ColabLarkWebhookProxyRoute(rawValue: rawRoute) {
            self.proxyRoute = parsed
        } else {
            self.proxyRoute = .systemDirect
        }
    }

    public func shouldNotify(eventKind: ColabLarkWebhookEventKind, wasAcquiredBySniper: Bool) -> Bool {
        guard enabled else { return false }
        switch eventKind {
        case .test:
            return true
        case .gpuAcquired:
            return wasAcquiredBySniper ? notifyOnSniperAcquire : notifyOnManualAcquire
        case .runtimeReady:
            guard notifyOnRuntimeReady else { return false }
            return wasAcquiredBySniper ? notifyOnSniperAcquire : notifyOnManualAcquire
        case .sessionReclaimed:
            return notifyOnReclaim
        case .runtimeError:
            return notifyOnError
        }
    }
}

// MARK: - Webhook Events, Delivery Phase & Validation

public enum ColabLarkWebhookEventKind: String, Codable, Sendable, Equatable, Hashable {
    case gpuAcquired = "gpu_acquired"
    case runtimeReady = "runtime_ready"
    case sessionReclaimed = "session_reclaimed"
    case runtimeError = "runtime_error"
    case test = "test"
}

public struct ColabLarkWebhookDedupKey: Sendable, Equatable, Hashable {
    public let runID: UInt64
    public let kind: ColabLarkWebhookEventKind
    public let detailKey: String

    public init(runID: UInt64, kind: ColabLarkWebhookEventKind, detailKey: String = "") {
        self.runID = runID
        self.kind = kind
        self.detailKey = detailKey
    }
}

public struct ColabLarkWebhookEvent: Sendable, Equatable {
    public let kind: ColabLarkWebhookEventKind
    public let runID: UInt64
    public let slotAlias: String
    public let accountEmail: String?
    public let accelerator: ColabAccelerator
    public let measuredVRAMGB: Double?
    public let runtimeRegion: String?
    public let recipe: ComputeRecipe
    public let modelDisplayName: String
    public let wasAcquiredBySniper: Bool
    public let localAccessURL: String?
    public let publicAccessURL: String?
    public let eventSummary: String?
    public let detailMessage: String?
    public let durationSeconds: Int?
    public let costCU: Double?
    public let dedupDetailKey: String
    public let timestamp: Date

    public init(
        kind: ColabLarkWebhookEventKind,
        runID: UInt64,
        slotAlias: String,
        accountEmail: String? = nil,
        accelerator: ColabAccelerator,
        measuredVRAMGB: Double? = nil,
        runtimeRegion: String? = nil,
        recipe: ComputeRecipe,
        modelDisplayName: String,
        wasAcquiredBySniper: Bool,
        localAccessURL: String? = nil,
        publicAccessURL: String? = nil,
        eventSummary: String? = nil,
        detailMessage: String? = nil,
        durationSeconds: Int? = nil,
        costCU: Double? = nil,
        dedupDetailKey: String = "",
        timestamp: Date = Date()
    ) {
        self.kind = kind
        self.runID = runID
        self.slotAlias = slotAlias
        self.accountEmail = accountEmail
        self.accelerator = accelerator
        self.measuredVRAMGB = measuredVRAMGB
        self.runtimeRegion = runtimeRegion
        self.recipe = recipe
        self.modelDisplayName = modelDisplayName
        self.wasAcquiredBySniper = wasAcquiredBySniper
        self.localAccessURL = localAccessURL
        self.publicAccessURL = publicAccessURL
        self.eventSummary = eventSummary
        self.detailMessage = detailMessage
        self.durationSeconds = durationSeconds
        self.costCU = costCU
        self.dedupDetailKey = dedupDetailKey
        self.timestamp = timestamp
    }

    public var dedupKey: ColabLarkWebhookDedupKey {
        ColabLarkWebhookDedupKey(runID: runID, kind: kind, detailKey: dedupDetailKey)
    }
}

public enum ColabLarkWebhookDeliveryPhase: Sendable, Equatable {
    case idle
    case sending
    case succeeded(Date)
    case failed(Date, String)
}

public enum ColabLarkWebhookError: LocalizedError, Sendable, Equatable {
    case missingWebhookURL
    case invalidWebhookURL(String)
    case httpStatusFailed(Int, String?)
    case larkAPIRejected(code: Int, message: String)
    case invalidResponsePayload
    case networkFailed(String)

    public var errorDescription: String? {
        switch self {
        case .missingWebhookURL:
            return "Webhook URL is not configured"
        case .invalidWebhookURL(let reason):
            return "Invalid Webhook URL: \(reason)"
        case .httpStatusFailed(let status, let detail):
            if let detail, !detail.isEmpty {
                return "Webhook HTTP \(status): \(detail)"
            }
            return "Webhook HTTP \(status)"
        case .larkAPIRejected(let code, let message):
            return "Webhook rejected (code=\(code)): \(message)"
        case .invalidResponsePayload:
            return "Webhook returned an invalid JSON response"
        case .networkFailed(let detail):
            return "Webhook request failed: \(detail)"
        }
    }

    public var isRetryable: Bool {
        switch self {
        case .networkFailed:
            return true
        case .httpStatusFailed(let status, _):
            return status == 429 || (500...599).contains(status)
        case .larkAPIRejected(let code, _):
            // 11232 = Lark rate limit; 45009 = WeCom rate limit; 130101 = DingTalk rate limit
            return code == 11232 || code == 45009 || code == 130101
        case .missingWebhookURL, .invalidWebhookURL, .invalidResponsePayload:
            return false
        }
    }
}

/// Fail-closed URL validator restricting production compute webhooks strictly to official HTTPS
/// endpoints for Feishu/Lark, Discord, WeCom, and DingTalk.
public enum ColabLarkWebhookURLValidator {
    public static let allowedHosts: Set<String> = ColabWebhookProvider.lark.allowedHosts
    public static let requiredPathPrefix = "/open-apis/bot/v2/hook/"

    /// Backward-compatible Lark/Feishu validation entry point.
    public static func validate(_ rawValue: String) -> Result<URL, ColabLarkWebhookError> {
        validate(rawValue, for: .lark)
    }

    /// Strict per-provider URL validator (fail-closed against SSRF, HTTP, custom ports, and malformed tokens).
    public static func validate(_ rawValue: String, for provider: ColabWebhookProvider) -> Result<URL, ColabLarkWebhookError> {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .failure(.invalidWebhookURL("URL cannot be empty"))
        }
        if trimmed.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) {
            return .failure(.invalidWebhookURL("URL contains control characters"))
        }
        guard let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "https"
        else {
            return .failure(.invalidWebhookURL("Only https:// URLs are allowed"))
        }
        guard let host = components.host?.lowercased(), provider.allowedHosts.contains(host) else {
            return .failure(.invalidWebhookURL(expectedHostMessage(for: provider)))
        }
        guard components.user == nil, components.password == nil else {
            return .failure(.invalidWebhookURL("Embedded credentials are not allowed"))
        }
        if let port = components.port, port != 443 {
            return .failure(.invalidWebhookURL("Custom ports are not allowed"))
        }
        guard components.fragment == nil else {
            return .failure(.invalidWebhookURL("URL fragments are not allowed"))
        }

        switch provider {
        case .lark:
            return validateLark(components)
        case .discord:
            return validateDiscord(components)
        case .wecom:
            return validateWeCom(components)
        case .dingtalk:
            return validateDingTalk(components)
        }
    }

    /// Detects and strictly validates a URL against any supported official webhook provider.
    public static func validateAnySupportedProvider(_ rawValue: String) -> Result<(provider: ColabWebhookProvider, url: URL), ColabLarkWebhookError> {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .failure(.invalidWebhookURL("URL cannot be empty"))
        }
        if let host = URLComponents(string: trimmed)?.host?.lowercased(),
           let matchedProvider = ColabWebhookProvider.allCases.first(where: { $0.allowedHosts.contains(host) }) {
            return validate(trimmed, for: matchedProvider).map { (matchedProvider, $0) }
        }
        return .failure(.invalidWebhookURL(
            "Host must be an official Lark/Feishu, Discord, WeCom (qyapi.weixin.qq.com), or DingTalk (oapi.dingtalk.com) webhook endpoint"
        ))
    }

    /// Returns the provider only if the raw value strictly passes that provider's URL validator.
    public static func detectProvider(for rawValue: String) -> ColabWebhookProvider? {
        if case .success(let matched) = validateAnySupportedProvider(rawValue) {
            return matched.provider
        }
        return nil
    }

    private static func expectedHostMessage(for provider: ColabWebhookProvider) -> String {
        switch provider {
        case .lark:
            return "Host must be open.feishu.cn or open.larksuite.com"
        case .discord:
            return "Host must be discord.com or discordapp.com"
        case .wecom:
            return "Host must be qyapi.weixin.qq.com"
        case .dingtalk:
            return "Host must be oapi.dingtalk.com"
        }
    }

    private static func validateLark(_ components: URLComponents) -> Result<URL, ColabLarkWebhookError> {
        let path = components.path
        guard path.hasPrefix(requiredPathPrefix) else {
            return .failure(.invalidWebhookURL("Path must start with \(requiredPathPrefix)"))
        }
        let tokenPart = String(path.dropFirst(requiredPathPrefix.count))
        guard isValidTokenSegment(tokenPart, minLength: 8, maxLength: 128), !tokenPart.contains("/") else {
            return .failure(.invalidWebhookURL("Webhook hook token segment is malformed"))
        }
        guard components.query == nil, let url = components.url else {
            return .failure(.invalidWebhookURL("Query parameters and fragments are not allowed"))
        }
        return .success(url)
    }

    private static func validateDiscord(_ components: URLComponents) -> Result<URL, ColabLarkWebhookError> {
        let segments = components.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        let idSegment: String
        let tokenSegment: String
        if segments.count == 4, segments[0] == "api", segments[1] == "webhooks" {
            idSegment = segments[2]
            tokenSegment = segments[3]
        } else if segments.count == 5,
                  segments[0] == "api",
                  segments[1].hasPrefix("v"),
                  segments[1].count >= 2,
                  segments[1].dropFirst().allSatisfy({ $0.isASCII && $0.isNumber }),
                  segments[2] == "webhooks" {
            idSegment = segments[3]
            tokenSegment = segments[4]
        } else {
            return .failure(.invalidWebhookURL("Discord path must be /api/webhooks/<id>/<token>"))
        }

        guard (15...25).contains(idSegment.count), idSegment.allSatisfy({ $0.isASCII && $0.isNumber }) else {
            return .failure(.invalidWebhookURL("Discord webhook ID segment is malformed"))
        }
        guard isValidTokenSegment(tokenSegment, minLength: 20, maxLength: 128) else {
            return .failure(.invalidWebhookURL("Discord webhook token segment is malformed"))
        }

        if let queryItems = components.queryItems, !queryItems.isEmpty {
            var seen = Set<String>()
            for item in queryItems {
                guard seen.insert(item.name).inserted else {
                    return .failure(.invalidWebhookURL("Duplicate query parameter '\(item.name)' is not allowed"))
                }
                switch item.name {
                case "thread_id":
                    guard let val = item.value,
                          (15...25).contains(val.count),
                          val.allSatisfy({ $0.isASCII && $0.isNumber })
                    else {
                        return .failure(.invalidWebhookURL("Discord thread_id query parameter is malformed"))
                    }
                case "wait":
                    guard item.value == "true" || item.value == "false" else {
                        return .failure(.invalidWebhookURL("Discord wait query parameter must be true or false"))
                    }
                default:
                    return .failure(.invalidWebhookURL("Unsupported Discord query parameter '\(item.name)'"))
                }
            }
        }
        guard let url = components.url else {
            return .failure(.invalidWebhookURL("Unable to construct Discord webhook URL"))
        }
        return .success(url)
    }

    private static func validateWeCom(_ components: URLComponents) -> Result<URL, ColabLarkWebhookError> {
        guard components.path == "/cgi-bin/webhook/send" else {
            return .failure(.invalidWebhookURL("WeCom path must be /cgi-bin/webhook/send"))
        }
        guard let items = components.queryItems, items.count == 1, items[0].name == "key",
              let keyVal = items[0].value, isValidTokenSegment(keyVal, minLength: 8, maxLength: 128)
        else {
            return .failure(.invalidWebhookURL("WeCom webhook URL must include only a valid key query parameter"))
        }
        guard let url = components.url else {
            return .failure(.invalidWebhookURL("Unable to construct WeCom webhook URL"))
        }
        return .success(url)
    }

    private static func validateDingTalk(_ components: URLComponents) -> Result<URL, ColabLarkWebhookError> {
        guard components.path == "/robot/send" else {
            return .failure(.invalidWebhookURL("DingTalk path must be /robot/send"))
        }
        guard let items = components.queryItems, items.count == 1, items[0].name == "access_token",
              let tokenVal = items[0].value, isValidTokenSegment(tokenVal, minLength: 8, maxLength: 128)
        else {
            return .failure(.invalidWebhookURL("DingTalk webhook URL must include only a valid access_token query parameter"))
        }
        guard let url = components.url else {
            return .failure(.invalidWebhookURL("Unable to construct DingTalk webhook URL"))
        }
        return .success(url)
    }

    private static func isValidTokenSegment(_ token: String, minLength: Int, maxLength: Int) -> Bool {
        guard token.count >= minLength, token.count <= maxLength else { return false }
        return token.unicodeScalars.allSatisfy { scalar in
            (scalar >= "a" && scalar <= "z")
                || (scalar >= "A" && scalar <= "Z")
                || (scalar >= "0" && scalar <= "9")
                || scalar == "-"
                || scalar == "_"
        }
    }
}

// MARK: - Multi-Platform Signing, Payload Builder & Response Parser

public enum ColabLarkWebhookPayloadBuilder {
    /// Computes the official Feishu/Lark custom bot HMAC-SHA256 signature:
    /// `Base64(HMAC-SHA256(key = "\(timestamp)\n\(secret)", message = ""))`
    public static func computeSignature(timestampSeconds: Int64, secret: String) -> String {
        let stringToSign = "\(timestampSeconds)\n\(secret)"
        let key = SymmetricKey(data: Data(stringToSign.utf8))
        let mac = HMAC<SHA256>.authenticationCode(for: Data(), using: key)
        return Data(mac).base64EncodedString()
    }

    /// Computes the official DingTalk custom robot HMAC-SHA256 signature:
    /// `Base64(HMAC-SHA256(key = secret, message = "\(timestampMs)\n\(secret)"))`
    public static func computeDingTalkSignature(timestampMilliseconds: Int64, secret: String) -> String {
        let stringToSign = "\(timestampMilliseconds)\n\(secret)"
        let key = SymmetricKey(data: Data(secret.utf8))
        let mac = HMAC<SHA256>.authenticationCode(for: Data(stringToSign.utf8), using: key)
        return Data(mac).base64EncodedString()
    }

    /// Strict RFC 3986 percent-encoding for URL query values (encodes `+`, `/`, `=`).
    public static func percentEncodeQueryValue(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    /// Returns the final POST URL for the target provider, appending dynamic DingTalk signature query parameters when configured.
    public static func signedRequestURL(
        baseURL: URL,
        provider: ColabWebhookProvider,
        secret: String?,
        timestampSeconds: Int64
    ) -> URL {
        guard provider == .dingtalk,
              let rawSecret = secret?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawSecret.isEmpty
        else {
            return baseURL
        }
        let timestampMs = timestampSeconds * 1000
        let rawSign = computeDingTalkSignature(timestampMilliseconds: timestampMs, secret: rawSecret)
        let encodedSign = percentEncodeQueryValue(rawSign)
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            return baseURL
        }
        let existingQuery = components.percentEncodedQuery ?? ""
        let signedSuffix = "timestamp=\(timestampMs)&sign=\(encodedSign)"
        components.percentEncodedQuery = existingQuery.isEmpty ? signedSuffix : "\(existingQuery)&\(signedSuffix)"
        return components.url ?? baseURL
    }

    public static func buildRequestBody(
        event: ColabLarkWebhookEvent,
        provider: ColabWebhookProvider = .lark,
        secret: String? = nil,
        timestampSeconds: Int64? = nil
    ) throws -> Data {
        let ts = timestampSeconds ?? Int64(event.timestamp.timeIntervalSince1970.rounded(.down))
        let payload: MCPJSONValue = switch provider {
        case .lark:
            buildLarkPayload(event: event, secret: secret, timestampSeconds: ts)
        case .discord:
            buildDiscordPayload(event: event, timestampSeconds: ts)
        case .wecom:
            buildWeComPayload(event: event, timestampSeconds: ts)
        case .dingtalk:
            buildDingTalkPayload(event: event, timestampSeconds: ts)
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(payload)
    }

    public static func parseResponse(
        statusCode: Int,
        data: Data,
        provider: ColabWebhookProvider = .lark
    ) -> Result<Void, ColabLarkWebhookError> {
        guard (200...299).contains(statusCode) else {
            let preview = String(data: data.prefix(256), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return .failure(.httpStatusFailed(statusCode, preview))
        }

        switch provider {
        case .discord:
            // Discord returns HTTP 204 No Content by default, or HTTP 200 with message JSON when ?wait=true.
            if statusCode == 204 || data.isEmpty {
                return .success(())
            }
            if let decoded = try? JSONDecoder().decode(MCPJSONValue.self, from: data),
               let obj = decoded.objectValue,
               let code = obj["code"]?.intValue, code != 0 {
                let msg = obj["message"]?.stringValue ?? "Unknown Discord error"
                return .failure(.larkAPIRejected(code: code, message: msg))
            }
            return .success(())

        case .lark:
            guard let decoded = try? JSONDecoder().decode(MCPJSONValue.self, from: data),
                  let obj = decoded.objectValue
            else {
                return .failure(.invalidResponsePayload)
            }
            if let code = obj["code"]?.intValue {
                if code == 0 { return .success(()) }
                let msg = obj["msg"]?.stringValue ?? "Unknown Lark error"
                return .failure(.larkAPIRejected(code: code, message: msg))
            }
            if let statusCodeVal = obj["StatusCode"]?.intValue {
                if statusCodeVal == 0 { return .success(()) }
                let msg = obj["StatusMessage"]?.stringValue ?? "Unknown Lark status error"
                return .failure(.larkAPIRejected(code: statusCodeVal, message: msg))
            }
            return .failure(.invalidResponsePayload)

        case .wecom, .dingtalk:
            guard let decoded = try? JSONDecoder().decode(MCPJSONValue.self, from: data),
                  let obj = decoded.objectValue,
                  let errcode = obj["errcode"]?.intValue
            else {
                return .failure(.invalidResponsePayload)
            }
            if errcode == 0 { return .success(()) }
            let msg = obj["errmsg"]?.stringValue ?? "Unknown webhook API error"
            return .failure(.larkAPIRejected(code: errcode, message: msg))
        }
    }

    // MARK: - Shared Presentation Model

    private struct EventPresentation {
        let title: String
        let larkTemplate: String
        let discordColor: Int
        let wecomFontColor: String
        let fields: [(label: String, value: String, inline: Bool)]
        let isoTimestamp: String
    }

    private static func presentation(for event: ColabLarkWebhookEvent, timestampSeconds: Int64) -> EventPresentation {
        let gpuLabel: String
        if let vram = event.measuredVRAMGB, vram > 0 {
            gpuLabel = "\(event.accelerator.cliFlagValue) (\(Int(vram.rounded())) GB)"
        } else {
            gpuLabel = event.accelerator.cliFlagValue
        }

        let (title, larkTemplate, discordColor, wecomColor): (String, String, Int, String) = switch event.kind {
        case .gpuAcquired:
            (
                event.wasAcquiredBySniper
                    ? "Himalaya 抢卡成功 · \(gpuLabel)"
                    : "Himalaya 已分配 GPU · \(gpuLabel)",
                "green",
                0x22C55E,
                "info"
            )
        case .runtimeReady:
            ("Himalaya Colab 服务已就绪 · \(gpuLabel)", "turquoise", 0x06B6D4, "info")
        case .sessionReclaimed:
            ("Himalaya 云算力已回收 · \(gpuLabel)", "orange", 0xF59E0B, "warning")
        case .runtimeError:
            ("Himalaya 云算力出现异常 · \(gpuLabel)", "red", 0xEF4444, "warning")
        case .test:
            ("Himalaya Webhook 测试推送", "blue", 0x3B82F6, "info")
        }

        let sourceLabel: String = switch event.kind {
        case .test: "手动测试"
        case .gpuAcquired, .runtimeReady, .sessionReclaimed, .runtimeError:
            event.wasAcquiredBySniper ? "Sniper 自动抢卡" : "手动启动"
        }

        var fields: [(label: String, value: String, inline: Bool)] = []
        if let summary = event.eventSummary?.trimmingCharacters(in: .whitespacesAndNewlines), !summary.isEmpty {
            fields.append(("事件说明", summary, false))
        }
        fields.append(("来源", sourceLabel, true))
        fields.append(("槽位", event.slotAlias, true))
        fields.append(("GPU", gpuLabel, true))
        fields.append(("任务", "\(event.recipe.rawValue.uppercased()) · \(event.modelDisplayName)", false))
        if let region = event.runtimeRegion, !region.isEmpty {
            fields.append(("区域", region, true))
        }
        if let accountEmail = event.accountEmail, !accountEmail.isEmpty {
            fields.append(("账号", accountEmail, true))
        }
        if let duration = event.durationSeconds, duration > 0 {
            fields.append(("运行时长", formatDuration(duration), true))
        }
        if let cost = event.costCU, cost > 0 {
            fields.append(("消耗", String(format: "%.2f CU", cost), true))
        }
        if let localURL = event.localAccessURL, !localURL.isEmpty {
            fields.append(("本机地址", "`\(localURL)`", false))
        }
        if let publicURL = event.publicAccessURL, !publicURL.isEmpty {
            fields.append(("公网隧道", publicURL, false))
        }
        if let detail = event.detailMessage?.trimmingCharacters(in: .whitespacesAndNewlines), !detail.isEmpty {
            let clipped = detail.count > 260 ? "\(detail.prefix(257))..." : detail
            fields.append(("详情", clipped, false))
        }
        let iso = ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: TimeInterval(timestampSeconds)))
        fields.append(("时间", iso, false))

        return EventPresentation(
            title: title,
            larkTemplate: larkTemplate,
            discordColor: discordColor,
            wecomFontColor: wecomColor,
            fields: fields,
            isoTimestamp: iso
        )
    }

    private static func formatDuration(_ seconds: Int) -> String {
        let clamped = max(0, seconds)
        let hours = clamped / 3600
        let minutes = (clamped % 3600) / 60
        let secs = clamped % 60
        if hours > 0 {
            return "\(hours)h \(minutes)m"
        }
        if minutes > 0 {
            return "\(minutes)m \(secs)s"
        }
        return "\(secs)s"
    }

    // MARK: - Provider Payload Builders

    private static func buildLarkPayload(
        event: ColabLarkWebhookEvent,
        secret: String?,
        timestampSeconds: Int64
    ) -> MCPJSONValue {
        let p = presentation(for: event, timestampSeconds: timestampSeconds)
        let lines = p.fields.map { "**\($0.label)：** \($0.value)" }
        let card: MCPJSONValue = .object([
            "config": .object([
                "wide_screen_mode": .bool(true)
            ]),
            "header": .object([
                "title": .object([
                    "tag": .string("plain_text"),
                    "content": .string(p.title)
                ]),
                "template": .string(p.larkTemplate)
            ]),
            "elements": .array([
                .object([
                    "tag": .string("div"),
                    "text": .object([
                        "tag": .string("lark_md"),
                        "content": .string(lines.joined(separator: "\n"))
                    ])
                ])
            ])
        ])

        var body: [String: MCPJSONValue] = [
            "msg_type": .string("interactive"),
            "card": card
        ]
        if let rawSecret = secret?.trimmingCharacters(in: .whitespacesAndNewlines), !rawSecret.isEmpty {
            body["timestamp"] = .string(String(timestampSeconds))
            body["sign"] = .string(computeSignature(timestampSeconds: timestampSeconds, secret: rawSecret))
        }
        return .object(body)
    }

    private static func buildDiscordPayload(
        event: ColabLarkWebhookEvent,
        timestampSeconds: Int64
    ) -> MCPJSONValue {
        let p = presentation(for: event, timestampSeconds: timestampSeconds)
        let embedFields: [MCPJSONValue] = p.fields
            .filter { $0.label != "时间" }
            .map { field in
                .object([
                    "name": .string(field.label),
                    "value": .string(field.value),
                    "inline": .bool(field.inline)
                ])
            }
        let embed: MCPJSONValue = .object([
            "title": .string(p.title),
            "color": .int(Int64(p.discordColor)),
            "fields": .array(embedFields),
            "footer": .object(["text": .string("Himalaya Compute")]),
            "timestamp": .string(p.isoTimestamp)
        ])
        return .object([
            "username": .string("Himalaya"),
            "embeds": .array([embed])
        ])
    }

    private static func buildWeComPayload(
        event: ColabLarkWebhookEvent,
        timestampSeconds: Int64
    ) -> MCPJSONValue {
        let p = presentation(for: event, timestampSeconds: timestampSeconds)
        var lines: [String] = ["### <font color=\"\(p.wecomFontColor)\">\(p.title)</font>"]
        for field in p.fields {
            lines.append("> **\(field.label)：** \(field.value)")
        }
        return .object([
            "msgtype": .string("markdown"),
            "markdown": .object([
                "content": .string(lines.joined(separator: "\n"))
            ])
        ])
    }

    private static func buildDingTalkPayload(
        event: ColabLarkWebhookEvent,
        timestampSeconds: Int64
    ) -> MCPJSONValue {
        let p = presentation(for: event, timestampSeconds: timestampSeconds)
        var lines: [String] = ["### \(p.title)"]
        for field in p.fields {
            lines.append("- **\(field.label)：** \(field.value)")
        }
        return .object([
            "msgtype": .string("markdown"),
            "markdown": .object([
                "title": .string(p.title),
                "text": .string(lines.joined(separator: "\n"))
            ])
        ])
    }
}

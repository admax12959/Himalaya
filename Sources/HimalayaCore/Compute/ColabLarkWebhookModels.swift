public import Foundation
import CryptoKit

// MARK: - Lark / Feishu Custom Bot Webhook Configuration

public enum ColabLarkWebhookProxyRoute: String, Codable, CaseIterable, Sendable, Equatable, Hashable, Identifiable {
    /// Follow macOS system proxy / direct network settings (recommended for Feishu China & Lark).
    case systemDirect
    /// Strictly route through Himalaya's configured external proxy when enabled (falls back to systemDirect when proxy is off).
    case followAppProxy

    public var id: String { rawValue }
}

public struct ColabLarkWebhookConfig: Codable, Sendable, Equatable, Hashable {
    public var enabled: Bool
    public var notifyOnSniperAcquire: Bool
    public var notifyOnManualAcquire: Bool
    public var notifyOnRuntimeReady: Bool
    public var proxyRoute: ColabLarkWebhookProxyRoute

    public init(
        enabled: Bool = false,
        notifyOnSniperAcquire: Bool = true,
        notifyOnManualAcquire: Bool = false,
        notifyOnRuntimeReady: Bool = true,
        proxyRoute: ColabLarkWebhookProxyRoute = .systemDirect
    ) {
        self.enabled = enabled
        self.notifyOnSniperAcquire = notifyOnSniperAcquire
        self.notifyOnManualAcquire = notifyOnManualAcquire
        self.notifyOnRuntimeReady = notifyOnRuntimeReady
        self.proxyRoute = proxyRoute
    }

    private enum CodingKeys: String, CodingKey {
        case enabled
        case notifyOnSniperAcquire
        case notifyOnManualAcquire
        case notifyOnRuntimeReady
        case proxyRoute
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.enabled = (try? c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? false
        self.notifyOnSniperAcquire = (try? c.decodeIfPresent(Bool.self, forKey: .notifyOnSniperAcquire)) ?? true
        self.notifyOnManualAcquire = (try? c.decodeIfPresent(Bool.self, forKey: .notifyOnManualAcquire)) ?? false
        self.notifyOnRuntimeReady = (try? c.decodeIfPresent(Bool.self, forKey: .notifyOnRuntimeReady)) ?? true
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
        }
    }
}

// MARK: - Webhook Events, Delivery Phase & Validation

public enum ColabLarkWebhookEventKind: String, Codable, Sendable, Equatable, Hashable {
    case gpuAcquired = "gpu_acquired"
    case runtimeReady = "runtime_ready"
    case test = "test"
}

public struct ColabLarkWebhookDedupKey: Sendable, Equatable, Hashable {
    public let runID: UInt64
    public let kind: ColabLarkWebhookEventKind

    public init(runID: UInt64, kind: ColabLarkWebhookEventKind) {
        self.runID = runID
        self.kind = kind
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
        self.timestamp = timestamp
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
            return "Lark Webhook URL is not configured"
        case .invalidWebhookURL(let reason):
            return "Invalid Lark Webhook URL: \(reason)"
        case .httpStatusFailed(let status, let detail):
            if let detail, !detail.isEmpty {
                return "Lark Webhook HTTP \(status): \(detail)"
            }
            return "Lark Webhook HTTP \(status)"
        case .larkAPIRejected(let code, let message):
            return "Lark Webhook rejected (code=\(code)): \(message)"
        case .invalidResponsePayload:
            return "Lark Webhook returned an invalid JSON response"
        case .networkFailed(let detail):
            return "Lark Webhook request failed: \(detail)"
        }
    }

    public var isRetryable: Bool {
        switch self {
        case .networkFailed:
            return true
        case .httpStatusFailed(let status, _):
            return status == 429 || (500...599).contains(status)
        case .larkAPIRejected(let code, _):
            // 11232 = rate limited by Lark custom bot webhook
            return code == 11232
        case .missingWebhookURL, .invalidWebhookURL, .invalidResponsePayload:
            return false
        }
    }
}

/// Fail-closed URL validator restricting production Lark/Feishu custom bot webhooks
/// strictly to official HTTPS endpoints on `open.feishu.cn` and `open.larksuite.com`.
public enum ColabLarkWebhookURLValidator {
    public static let allowedHosts: Set<String> = [
        "open.feishu.cn",
        "open.larksuite.com"
    ]
    public static let requiredPathPrefix = "/open-apis/bot/v2/hook/"

    public static func validate(_ rawValue: String) -> Result<URL, ColabLarkWebhookError> {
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
        guard let host = components.host?.lowercased(), allowedHosts.contains(host) else {
            return .failure(.invalidWebhookURL("Host must be open.feishu.cn or open.larksuite.com"))
        }
        guard components.user == nil, components.password == nil else {
            return .failure(.invalidWebhookURL("Embedded credentials are not allowed"))
        }
        if let port = components.port, port != 443 {
            return .failure(.invalidWebhookURL("Custom ports are not allowed"))
        }
        let path = components.path
        guard path.hasPrefix(requiredPathPrefix) else {
            return .failure(.invalidWebhookURL("Path must start with \(requiredPathPrefix)"))
        }
        let tokenPart = String(path.dropFirst(requiredPathPrefix.count))
        guard !tokenPart.isEmpty,
              !tokenPart.contains("/"),
              tokenPart.count >= 8,
              tokenPart.count <= 128,
              tokenPart.unicodeScalars.allSatisfy({ scalar in
                  (scalar >= "a" && scalar <= "z")
                      || (scalar >= "A" && scalar <= "Z")
                      || (scalar >= "0" && scalar <= "9")
                      || scalar == "-"
                      || scalar == "_"
              })
        else {
            return .failure(.invalidWebhookURL("Webhook hook token segment is malformed"))
        }
        guard components.query == nil, components.fragment == nil, let url = components.url else {
            return .failure(.invalidWebhookURL("Query parameters and fragments are not allowed"))
        }
        return .success(url)
    }
}

// MARK: - HMAC-SHA256 Signing & Interactive Card Builder

public enum ColabLarkWebhookPayloadBuilder {
    /// Computes the official Feishu/Lark custom bot HMAC-SHA256 signature:
    /// `Base64(HMAC-SHA256(key = "\(timestamp)\n\(secret)", message = ""))`
    public static func computeSignature(timestampSeconds: Int64, secret: String) -> String {
        let stringToSign = "\(timestampSeconds)\n\(secret)"
        let key = SymmetricKey(data: Data(stringToSign.utf8))
        let mac = HMAC<SHA256>.authenticationCode(for: Data(), using: key)
        return Data(mac).base64EncodedString()
    }

    public static func buildRequestBody(
        event: ColabLarkWebhookEvent,
        secret: String? = nil,
        timestampSeconds: Int64? = nil
    ) throws -> Data {
        let ts = timestampSeconds ?? Int64(event.timestamp.timeIntervalSince1970.rounded(.down))
        let card = buildInteractiveCard(for: event, timestampSeconds: ts)

        var body: [String: MCPJSONValue] = [
            "msg_type": .string("interactive"),
            "card": card
        ]
        if let rawSecret = secret?.trimmingCharacters(in: .whitespacesAndNewlines), !rawSecret.isEmpty {
            body["timestamp"] = .string(String(ts))
            body["sign"] = .string(computeSignature(timestampSeconds: ts, secret: rawSecret))
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(MCPJSONValue.object(body))
    }

    public static func parseResponse(statusCode: Int, data: Data) -> Result<Void, ColabLarkWebhookError> {
        guard (200...299).contains(statusCode) else {
            let preview = String(data: data.prefix(256), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return .failure(.httpStatusFailed(statusCode, preview))
        }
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
    }

    private static func buildInteractiveCard(
        for event: ColabLarkWebhookEvent,
        timestampSeconds: Int64
    ) -> MCPJSONValue {
        let gpuLabel: String
        if let vram = event.measuredVRAMGB, vram > 0 {
            gpuLabel = "\(event.accelerator.cliFlagValue) (\(Int(vram.rounded())) GB)"
        } else {
            gpuLabel = event.accelerator.cliFlagValue
        }

        let (title, template): (String, String) = switch event.kind {
        case .gpuAcquired:
            (
                event.wasAcquiredBySniper
                    ? "Himalaya 抢卡成功 · \(gpuLabel)"
                    : "Himalaya 已分配 GPU · \(gpuLabel)",
                "green"
            )
        case .runtimeReady:
            ("Himalaya Colab 服务已就绪 · \(gpuLabel)", "turquoise")
        case .test:
            ("Himalaya Lark Webhook 测试推送", "blue")
        }

        let sourceLabel: String = switch event.kind {
        case .test: "手动测试"
        case .gpuAcquired, .runtimeReady:
            event.wasAcquiredBySniper ? "Sniper 自动抢卡" : "手动启动"
        }

        var lines: [String] = [
            "**来源：** \(sourceLabel)",
            "**槽位：** \(event.slotAlias)",
            "**GPU：** \(gpuLabel)",
            "**任务：** \(event.recipe.rawValue.uppercased()) · \(event.modelDisplayName)"
        ]
        if let region = event.runtimeRegion, !region.isEmpty {
            lines.append("**区域：** \(region)")
        }
        if let accountEmail = event.accountEmail, !accountEmail.isEmpty {
            lines.append("**账号：** \(accountEmail)")
        }
        if let localURL = event.localAccessURL, !localURL.isEmpty {
            lines.append("**本机地址：** `\(localURL)`")
        }
        if let publicURL = event.publicAccessURL, !publicURL.isEmpty {
            lines.append("**公网隧道：** \(publicURL)")
        }
        let iso = ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: TimeInterval(timestampSeconds)))
        lines.append("**时间：** \(iso)")

        return .object([
            "config": .object([
                "wide_screen_mode": .bool(true)
            ]),
            "header": .object([
                "title": .object([
                    "tag": .string("plain_text"),
                    "content": .string(title)
                ]),
                "template": .string(template)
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
    }
}

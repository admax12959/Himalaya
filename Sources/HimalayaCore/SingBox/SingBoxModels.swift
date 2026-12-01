public import Foundation

/// Deterministic, Sendable JSON AST for sing-box configuration compilation and sanitization.
public enum JSONValue: Sendable, Equatable, Hashable, Codable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let b = try? container.decode(Bool.self) {
            self = .bool(b)
        } else if let i = try? container.decode(Int.self) {
            self = .int(i)
        } else if let d = try? container.decode(Double.self) {
            self = .double(d)
        } else if let s = try? container.decode(String.self) {
            self = .string(s)
        } else if let arr = try? container.decode([JSONValue].self) {
            self = .array(arr)
        } else if let obj = try? container.decode([String: JSONValue].self) {
            self = .object(obj)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSON value")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let b): try container.encode(b)
        case .int(let i): try container.encode(i)
        case .double(let d): try container.encode(d)
        case .string(let s): try container.encode(s)
        case .array(let a): try container.encode(a)
        case .object(let o): try container.encode(o)
        }
    }

    public static func parse(_ jsonString: String) throws -> JSONValue {
        guard let data = jsonString.data(using: .utf8) else {
            throw SingBoxConfigError.invalidUTF8
        }
        return try JSONDecoder().decode(JSONValue.self, from: data)
    }

    public func prettyJSONString() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(self)
        guard let str = String(data: data, encoding: .utf8) else {
            throw SingBoxConfigError.invalidUTF8
        }
        return str + "\n"
    }

    /// Recursively strips `tls.insecure` from every object in the tree.
    public func strippingTLSInsecure() -> JSONValue {
        switch self {
        case .array(let items):
            return .array(items.map { $0.strippingTLSInsecure() })
        case .object(var dict):
            if case .object(var tlsObj) = dict["tls"] {
                tlsObj.removeValue(forKey: "insecure")
                dict["tls"] = .object(tlsObj).strippingTLSInsecure()
            }
            for (k, v) in dict where k != "tls" {
                dict[k] = v.strippingTLSInsecure()
            }
            return .object(dict)
        default:
            return self
        }
    }
}

public enum SingBoxConfigError: Error, Sendable, Equatable, LocalizedError {
    case invalidUTF8
    case invalidTemplateJSON(String)
    case noNodesAvailable
    case invalidSubscriptionInput(String)

    public var errorDescription: String? {
        switch self {
        case .invalidUTF8: return "Invalid UTF-8 text"
        case .invalidTemplateJSON(let detail): return "Invalid template JSON: \(detail)"
        case .noNodesAvailable: return "No proxy nodes available"
        case .invalidSubscriptionInput(let detail): return "Invalid subscription input: \(detail)"
        }
    }
}

public struct SingBoxVersion: Sendable, Equatable, Hashable, Comparable, Codable {
    public let major: Int
    public let minor: Int
    public let patch: Int

    public init(major: Int, minor: Int, patch: Int = 0) {
        self.major = major
        self.minor = minor
        self.patch = patch
    }

    public static let v1_13 = SingBoxVersion(major: 1, minor: 13, patch: 0)
    public static let v1_14 = SingBoxVersion(major: 1, minor: 14, patch: 0)

    public static func < (lhs: SingBoxVersion, rhs: SingBoxVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        return lhs.patch < rhs.patch
    }

    public static func parse(from versionOutput: String) -> SingBoxVersion? {
        // Matches e.g. "sing-box version 1.14.0-beta.1" or "1.13.4"
        let pattern = #"(\d+)\.(\d+)(?:\.(\d+))?"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: versionOutput, range: NSRange(versionOutput.startIndex..., in: versionOutput)),
              let r1 = Range(match.range(at: 1), in: versionOutput),
              let r2 = Range(match.range(at: 2), in: versionOutput),
              let maj = Int(versionOutput[r1]),
              let min = Int(versionOutput[r2])
        else {
            return nil
        }
        var pat = 0
        if match.range(at: 3).location != NSNotFound,
           let r3 = Range(match.range(at: 3), in: versionOutput),
           let p = Int(versionOutput[r3]) {
            pat = p
        }
        return SingBoxVersion(major: maj, minor: min, patch: pat)
    }

    public var displayString: String {
        "\(major).\(minor).\(patch)"
    }
}

public enum SingBoxRoutingMode: String, Codable, CaseIterable, Sendable, Equatable, Hashable {
    case failClosed2081
    case smartRouting2081
}

public enum SingBoxOutboundPolicy: String, Codable, CaseIterable, Sendable, Equatable, Hashable {
    case autoTCPFirst
    case manualSelector
}

public enum SingBoxNodeTransport: String, Codable, Sendable, Equatable, Hashable {
    case tcp
    case udp
}

public struct SingBoxParsedNode: Codable, Sendable, Equatable, Hashable, Identifiable {
    public var id: String { tag }
    public let tag: String
    public let protocolType: String
    public let server: String
    public let serverPort: Int
    public let transport: SingBoxNodeTransport
    public let outboundJSON: [String: JSONValue]

    public init(
        tag: String,
        protocolType: String,
        server: String,
        serverPort: Int,
        transport: SingBoxNodeTransport,
        outboundJSON: [String: JSONValue]
    ) {
        self.tag = tag
        self.protocolType = protocolType
        self.server = server
        self.serverPort = serverPort
        self.transport = transport
        self.outboundJSON = outboundJSON
    }

    public var isTCP: Bool {
        transport == .tcp
    }

    public var isUDPOnly: Bool {
        protocolType == "hysteria2" || protocolType == "tuic" || transport == .udp
    }
}

public struct SingBoxProfileConfig: Codable, Sendable, Equatable {
    public var listenPort: Int
    public var routingMode: SingBoxRoutingMode
    public var outboundPolicy: SingBoxOutboundPolicy
    public var selectedNodeTag: String?
    public var customTemplateJSON: String?
    public var subscriptionURL: String?
    public var rawNodeInput: String
    public var parsedNodes: [SingBoxParsedNode]
    public var autoStartOnLogin: Bool

    public init(
        listenPort: Int = 2081,
        routingMode: SingBoxRoutingMode = .failClosed2081,
        outboundPolicy: SingBoxOutboundPolicy = .autoTCPFirst,
        selectedNodeTag: String? = nil,
        customTemplateJSON: String? = nil,
        subscriptionURL: String? = nil,
        rawNodeInput: String = "",
        parsedNodes: [SingBoxParsedNode] = [],
        autoStartOnLogin: Bool = false
    ) {
        self.listenPort = listenPort
        self.routingMode = routingMode
        self.outboundPolicy = outboundPolicy
        self.selectedNodeTag = selectedNodeTag
        self.customTemplateJSON = customTemplateJSON
        self.subscriptionURL = subscriptionURL
        self.rawNodeInput = rawNodeInput
        self.parsedNodes = parsedNodes
        self.autoStartOnLogin = autoStartOnLogin
    }

    private enum CodingKeys: String, CodingKey {
        case listenPort
        case routingMode
        case outboundPolicy
        case selectedNodeTag
        case customTemplateJSON
        case subscriptionURL
        case rawNodeInput
        case parsedNodes
        case autoStartOnLogin
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.listenPort = try c.decodeIfPresent(Int.self, forKey: .listenPort) ?? 2081
        self.routingMode = try c.decodeIfPresent(SingBoxRoutingMode.self, forKey: .routingMode) ?? .failClosed2081
        self.outboundPolicy = try c.decodeIfPresent(SingBoxOutboundPolicy.self, forKey: .outboundPolicy) ?? .autoTCPFirst
        self.selectedNodeTag = try c.decodeIfPresent(String.self, forKey: .selectedNodeTag)
        self.customTemplateJSON = try c.decodeIfPresent(String.self, forKey: .customTemplateJSON)
        self.subscriptionURL = try c.decodeIfPresent(String.self, forKey: .subscriptionURL)
        self.rawNodeInput = try c.decodeIfPresent(String.self, forKey: .rawNodeInput) ?? ""
        self.parsedNodes = try c.decodeIfPresent([SingBoxParsedNode].self, forKey: .parsedNodes) ?? []
        self.autoStartOnLogin = try c.decodeIfPresent(Bool.self, forKey: .autoStartOnLogin) ?? false
    }
}

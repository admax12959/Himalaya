public import Foundation

// MARK: - Dynamic JSON Value (Zero-Dependency Sendable Codable)

public enum MCPJSONValue: Sendable, Equatable, Hashable, Codable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([MCPJSONValue])
    case object([String: MCPJSONValue])

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let boolVal = try? container.decode(Bool.self) {
            self = .bool(boolVal)
        } else if let intVal = try? container.decode(Int64.self) {
            self = .int(intVal)
        } else if let doubleVal = try? container.decode(Double.self) {
            self = .double(doubleVal)
        } else if let stringVal = try? container.decode(String.self) {
            self = .string(stringVal)
        } else if let arrayVal = try? container.decode([MCPJSONValue].self) {
            self = .array(arrayVal)
        } else if let objectVal = try? container.decode([String: MCPJSONValue].self) {
            self = .object(objectVal)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unsupported JSON value"
            )
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case .bool(let v):
            try container.encode(v)
        case .int(let v):
            try container.encode(v)
        case .double(let v):
            try container.encode(v)
        case .string(let v):
            try container.encode(v)
        case .array(let v):
            try container.encode(v)
        case .object(let v):
            try container.encode(v)
        }
    }

    public var stringValue: String? {
        if case .string(let v) = self { return v }
        return nil
    }

    public var boolValue: Bool? {
        if case .bool(let v) = self { return v }
        return nil
    }

    public var intValue: Int? {
        switch self {
        case .int(let v): return Int(exactly: v)
        case .double(let d) where d.isFinite && d.rounded(.towardZero) == d: return Int(exactly: Int64(d))
        default: return nil
        }
    }

    public var doubleValue: Double? {
        switch self {
        case .double(let d): return d
        case .int(let i): return Double(i)
        default: return nil
        }
    }

    public var arrayValue: [MCPJSONValue]? {
        if case .array(let v) = self { return v }
        return nil
    }

    public var objectValue: [String: MCPJSONValue]? {
        if case .object(let v) = self { return v }
        return nil
    }

    public subscript(key: String) -> MCPJSONValue? {
        if case .object(let dict) = self { return dict[key] }
        return nil
    }
}

// MARK: - JSON-RPC 2.0 Framing

public enum MCPRequestID: Sendable, Equatable, Hashable, Codable {
    case int(Int64)
    case string(String)

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let intVal = try? container.decode(Int64.self) {
            self = .int(intVal)
        } else if let strVal = try? container.decode(String.self) {
            self = .string(strVal)
        } else {
            throw DecodingError.typeMismatch(
                MCPRequestID.self,
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "JSON-RPC id must be an integer or string"
                )
            )
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .int(let v): try container.encode(v)
        case .string(let v): try container.encode(v)
        }
    }
}

public struct MCPJSONRPCRequest: Sendable, Equatable, Codable {
    public let jsonrpc: String
    public let id: MCPRequestID?
    public let method: String
    public let params: MCPJSONValue?

    public init(
        jsonrpc: String = "2.0",
        id: MCPRequestID? = nil,
        method: String,
        params: MCPJSONValue? = nil
    ) {
        self.jsonrpc = jsonrpc
        self.id = id
        self.method = method
        self.params = params
    }
}

public struct MCPJSONRPCError: Sendable, Equatable, Codable {
    public static let parseError = -32700
    public static let invalidRequest = -32600
    public static let methodNotFound = -32601
    public static let invalidParams = -32602
    public static let internalError = -32603
    public static let serverUnavailable = -32002

    public let code: Int
    public let message: String
    public let data: MCPJSONValue?

    public init(code: Int, message: String, data: MCPJSONValue? = nil) {
        self.code = code
        self.message = message
        self.data = data
    }
}

public struct MCPJSONRPCResponse: Sendable, Equatable, Codable {
    public let jsonrpc: String
    public let id: MCPRequestID?
    public let result: MCPJSONValue?
    public let error: MCPJSONRPCError?

    public init(id: MCPRequestID?, result: MCPJSONValue) {
        self.jsonrpc = "2.0"
        self.id = id
        self.result = result
        self.error = nil
    }

    public init(id: MCPRequestID?, error: MCPJSONRPCError) {
        self.jsonrpc = "2.0"
        self.id = id
        self.result = nil
        self.error = error
    }
}

// MARK: - MCP Tool Schema & Call Result

public struct MCPToolAnnotations: Sendable, Equatable, Hashable, Codable {
    public let title: String?
    public let readOnlyHint: Bool?
    public let destructiveHint: Bool?
    public let idempotentHint: Bool?
    public let openWorldHint: Bool?

    public init(
        title: String? = nil,
        readOnlyHint: Bool? = nil,
        destructiveHint: Bool? = nil,
        idempotentHint: Bool? = nil,
        openWorldHint: Bool? = nil
    ) {
        self.title = title
        self.readOnlyHint = readOnlyHint
        self.destructiveHint = destructiveHint
        self.idempotentHint = idempotentHint
        self.openWorldHint = openWorldHint
    }

    public func toJSONValue() -> MCPJSONValue {
        var obj: [String: MCPJSONValue] = [:]
        if let title { obj["title"] = .string(title) }
        if let readOnlyHint { obj["readOnlyHint"] = .bool(readOnlyHint) }
        if let destructiveHint { obj["destructiveHint"] = .bool(destructiveHint) }
        if let idempotentHint { obj["idempotentHint"] = .bool(idempotentHint) }
        if let openWorldHint { obj["openWorldHint"] = .bool(openWorldHint) }
        return .object(obj)
    }
}

public struct MCPToolDefinition: Sendable, Equatable, Hashable, Codable {
    public let name: String
    public let description: String
    public let inputSchema: MCPJSONValue
    public let annotations: MCPToolAnnotations?

    public init(
        name: String,
        description: String,
        inputSchema: MCPJSONValue,
        annotations: MCPToolAnnotations? = nil
    ) {
        self.name = name
        self.description = description
        self.inputSchema = inputSchema
        self.annotations = annotations
    }

    public func toJSONValue() -> MCPJSONValue {
        var obj: [String: MCPJSONValue] = [
            "name": .string(name),
            "description": .string(description),
            "inputSchema": inputSchema
        ]
        if let annotations {
            obj["annotations"] = annotations.toJSONValue()
        }
        return .object(obj)
    }
}

public struct MCPContentBlock: Sendable, Equatable, Hashable, Codable {
    public let type: String
    public let text: String

    public init(type: String = "text", text: String) {
        self.type = type
        self.text = text
    }

    public func toJSONValue() -> MCPJSONValue {
        .object([
            "type": .string(type),
            "text": .string(text)
        ])
    }
}

public struct MCPToolCallResult: Sendable, Equatable, Hashable, Codable {
    public let content: [MCPContentBlock]
    public let isError: Bool

    public init(content: [MCPContentBlock], isError: Bool = false) {
        self.content = content
        self.isError = isError
    }

    public static func text(_ message: String, isError: Bool = false) -> MCPToolCallResult {
        MCPToolCallResult(content: [MCPContentBlock(text: message)], isError: isError)
    }

    public static func error(_ message: String) -> MCPToolCallResult {
        .text(message, isError: true)
    }

    public static func json<T: Encodable>(_ value: T, isError: Bool = false) -> MCPToolCallResult {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        do {
            let data = try encoder.encode(value)
            let text = String(data: data, encoding: .utf8) ?? "{}"
            return MCPToolCallResult(content: [MCPContentBlock(text: text)], isError: isError)
        } catch {
            return .error("Failed encoding tool result JSON: \(error.localizedDescription)")
        }
    }

    public func toJSONValue() -> MCPJSONValue {
        .object([
            "content": .array(content.map { $0.toJSONValue() }),
            "isError": .bool(isError)
        ])
    }
}

// MARK: - Module-Agnostic Tool Provider & Router

public protocol MCPToolProvider: Sendable {
    var namespace: String { get }
    func listTools() async -> [MCPToolDefinition]
    func callTool(name: String, arguments: [String: MCPJSONValue]) async -> MCPToolCallResult?
}

public actor MCPServerRouter {
    public static let supportedProtocolVersions: [String] = [
        "2025-03-26",
        "2024-11-05"
    ]
    public static let defaultProtocolVersion: String = "2025-03-26"

    public let serverName: String
    public let serverVersion: String
    private var providers: [any MCPToolProvider]

    public init(
        serverName: String = "Himalaya",
        serverVersion: String = "1.0.0",
        providers: [any MCPToolProvider] = []
    ) {
        self.serverName = serverName
        self.serverVersion = serverVersion
        self.providers = providers
    }

    public func register(provider: any MCPToolProvider) {
        providers.removeAll { $0.namespace == provider.namespace }
        providers.append(provider)
    }

    public func registeredNamespaces() -> [String] {
        providers.map(\.namespace)
    }

    public func allTools() async -> [MCPToolDefinition] {
        var result: [MCPToolDefinition] = []
        for provider in providers {
            let tools = await provider.listTools()
            result.append(contentsOf: tools)
        }
        return result
    }

    public func handleMessageData(_ data: Data) async -> Data? {
        let decoder = JSONDecoder()
        let request: MCPJSONRPCRequest
        do {
            request = try decoder.decode(MCPJSONRPCRequest.self, from: data)
        } catch {
            return encodeResponse(
                MCPJSONRPCResponse(
                    id: nil,
                    error: MCPJSONRPCError(
                        code: MCPJSONRPCError.parseError,
                        message: "Invalid JSON-RPC payload: \(error.localizedDescription)"
                    )
                )
            )
        }

        guard let response = await handle(request: request) else {
            return nil
        }
        return encodeResponse(response)
    }

    public func handle(request: MCPJSONRPCRequest) async -> MCPJSONRPCResponse? {
        guard request.jsonrpc == "2.0" else {
            return MCPJSONRPCResponse(
                id: request.id,
                error: MCPJSONRPCError(
                    code: MCPJSONRPCError.invalidRequest,
                    message: "Unsupported jsonrpc version '\(request.jsonrpc)'; expected '2.0'"
                )
            )
        }

        // JSON-RPC notifications have no id and MUST NOT produce a response.
        let isNotification = (request.id == nil)

        switch request.method {
        case "initialize":
            let requestedVersion = request.params?["protocolVersion"]?.stringValue
            let negotiatedVersion: String
            if let requestedVersion, Self.supportedProtocolVersions.contains(requestedVersion) {
                negotiatedVersion = requestedVersion
            } else {
                negotiatedVersion = Self.defaultProtocolVersion
            }
            let result: MCPJSONValue = .object([
                "protocolVersion": .string(negotiatedVersion),
                "capabilities": .object([
                    "tools": .object([
                        "listChanged": .bool(false)
                    ])
                ]),
                "serverInfo": .object([
                    "name": .string(serverName),
                    "version": .string(serverVersion)
                ])
            ])
            return isNotification ? nil : MCPJSONRPCResponse(id: request.id, result: result)

        case "notifications/initialized", "notifications/cancelled":
            return nil

        case "ping":
            return isNotification ? nil : MCPJSONRPCResponse(id: request.id, result: .object([:]))

        case "tools/list":
            let tools = await allTools()
            let result: MCPJSONValue = .object([
                "tools": .array(tools.map { $0.toJSONValue() })
            ])
            return isNotification ? nil : MCPJSONRPCResponse(id: request.id, result: result)

        case "tools/call":
            guard !isNotification else { return nil }
            guard let paramsObj = request.params?.objectValue,
                  let toolName = paramsObj["name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !toolName.isEmpty
            else {
                return MCPJSONRPCResponse(
                    id: request.id,
                    error: MCPJSONRPCError(
                        code: MCPJSONRPCError.invalidParams,
                        message: "Missing required parameter 'name' in tools/call"
                    )
                )
            }
            let arguments: [String: MCPJSONValue]
            if let rawArgs = paramsObj["arguments"] {
                guard let dict = rawArgs.objectValue else {
                    return MCPJSONRPCResponse(
                        id: request.id,
                        error: MCPJSONRPCError(
                            code: MCPJSONRPCError.invalidParams,
                            message: "Parameter 'arguments' must be a JSON object"
                        )
                    )
                }
                arguments = dict
            } else {
                arguments = [:]
            }

            for provider in providers {
                if let callResult = await provider.callTool(name: toolName, arguments: arguments) {
                    return MCPJSONRPCResponse(id: request.id, result: callResult.toJSONValue())
                }
            }
            return MCPJSONRPCResponse(
                id: request.id,
                error: MCPJSONRPCError(
                    code: MCPJSONRPCError.invalidParams,
                    message: "Unknown MCP tool: \(toolName)"
                )
            )

        case "resources/list":
            return isNotification ? nil : MCPJSONRPCResponse(id: request.id, result: .object(["resources": .array([])]))

        case "prompts/list":
            return isNotification ? nil : MCPJSONRPCResponse(id: request.id, result: .object(["prompts": .array([])]))

        default:
            guard !isNotification else { return nil }
            return MCPJSONRPCResponse(
                id: request.id,
                error: MCPJSONRPCError(
                    code: MCPJSONRPCError.methodNotFound,
                    message: "Method not found: \(request.method)"
                )
            )
        }
    }

    private func encodeResponse(_ response: MCPJSONRPCResponse) -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try? encoder.encode(response)
    }
}

// MARK: - JSON Schema Construction Helpers

public enum MCPSchema {
    public static func object(
        properties: [String: MCPJSONValue] = [:],
        required: [String] = []
    ) -> MCPJSONValue {
        var obj: [String: MCPJSONValue] = [
            "type": .string("object"),
            "properties": .object(properties),
            "additionalProperties": .bool(false)
        ]
        if !required.isEmpty {
            obj["required"] = .array(required.map { .string($0) })
        }
        return .object(obj)
    }

    public static func string(_ description: String, enumValues: [String]? = nil) -> MCPJSONValue {
        var obj: [String: MCPJSONValue] = [
            "type": .string("string"),
            "description": .string(description)
        ]
        if let enumValues {
            obj["enum"] = .array(enumValues.map { .string($0) })
        }
        return .object(obj)
    }

    public static func integer(_ description: String, minimum: Int? = nil, maximum: Int? = nil) -> MCPJSONValue {
        var obj: [String: MCPJSONValue] = [
            "type": .string("integer"),
            "description": .string(description)
        ]
        if let minimum { obj["minimum"] = .int(Int64(minimum)) }
        if let maximum { obj["maximum"] = .int(Int64(maximum)) }
        return .object(obj)
    }

    public static func number(_ description: String) -> MCPJSONValue {
        .object([
            "type": .string("number"),
            "description": .string(description)
        ])
    }

    public static func boolean(_ description: String) -> MCPJSONValue {
        .object([
            "type": .string("boolean"),
            "description": .string(description)
        ])
    }

    public static func stringArray(_ description: String, enumValues: [String]? = nil) -> MCPJSONValue {
        var items: [String: MCPJSONValue] = ["type": .string("string")]
        if let enumValues {
            items["enum"] = .array(enumValues.map { .string($0) })
        }
        return .object([
            "type": .string("array"),
            "description": .string(description),
            "items": .object(items)
        ])
    }
}

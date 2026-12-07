public import Foundation
internal import HimalayaCore

/// Typed fail-closed error surface for `ProtobufWireReader`.
public enum ProtobufWireError: Error, Sendable, Equatable {
    case blobTooLarge(size: Int, limit: Int)
    case maxNestingDepthExceeded(limit: Int)
    case truncatedInput
    case malformedVarint
    case invalidTag(UInt64)
    case unsupportedWireType(UInt8)
    case lengthExceedsBounds(length: UInt64, remaining: Int)
}

/// Decoded wire-format protobuf field value.
public enum ProtobufWireValue: Sendable, Equatable {
    case varint(UInt64)
    case fixed64(UInt64)
    case lengthDelimited(Data)
    case fixed32(UInt32)
}

/// Single decoded wire-format protobuf field.
public struct ProtobufWireField: Sendable, Equatable {
    public let fieldNumber: UInt32
    public let value: ProtobufWireValue

    public init(fieldNumber: UInt32, value: ProtobufWireValue) {
        self.fieldNumber = fieldNumber
        self.value = value
    }
}

/// Per-step token counters decoded from `steps.metadata` tag 9 (`StepUsage`).
public struct AntigravityStepUsagePayload: Sendable, Equatable {
    public let inputTokens: Int64
    public let billedOutputTokens: Int64
    public let cacheWriteTokens: Int64
    public let cacheReadTokens: Int64
    public let thinkingTokens: Int64?
    public let responseOutputTokens: Int64?
    public let hasExplicitCacheFields: Bool

    public init(
        inputTokens: Int64 = 0,
        billedOutputTokens: Int64 = 0,
        cacheWriteTokens: Int64 = 0,
        cacheReadTokens: Int64 = 0,
        thinkingTokens: Int64? = nil,
        responseOutputTokens: Int64? = nil,
        hasExplicitCacheFields: Bool = false
    ) {
        self.inputTokens = inputTokens
        self.billedOutputTokens = billedOutputTokens
        self.cacheWriteTokens = cacheWriteTokens
        self.cacheReadTokens = cacheReadTokens
        self.thinkingTokens = thinkingTokens
        self.responseOutputTokens = responseOutputTokens
        self.hasExplicitCacheFields = hasExplicitCacheFields
    }

    public var effectiveOutputTokens: Int64 {
        if let visible = responseOutputTokens {
            return UsageTokenLimits.saturatingAdd(visible, thinkingTokens ?? 0)
        }
        return billedOutputTokens > 0 ? billedOutputTokens : (thinkingTokens ?? 0)
    }
}

/// Extracted payload from Antigravity `steps.metadata` protobuf column.
public struct AntigravityStepMetadataPayload: Sendable, Equatable {
    public let timestamp: Date?
    public let generationIndex: Int?
    public let sourceSession: String?
    public let stepUsage: AntigravityStepUsagePayload?

    public init(
        timestamp: Date?,
        generationIndex: Int?,
        sourceSession: String? = nil,
        stepUsage: AntigravityStepUsagePayload? = nil
    ) {
        self.timestamp = timestamp
        self.generationIndex = generationIndex
        self.sourceSession = sourceSession
        self.stepUsage = stepUsage
    }
}

/// Extracted payload from Antigravity `gen_metadata.data` protobuf column.
public struct AntigravityGenMetadataPayload: Sendable, Equatable {
    public let canonicalModel: String?
    public let displayLabel: String?
    public let ttftMs: Int64?
    public let streamingMs: Int64?
    public let modelEnum: Int64?
    public let inputTokens: Int64
    public let outputTokens: Int64
    public let cacheWriteTokens: Int64
    public let cacheReadTokens: Int64
    public let thinkingTokens: Int64?
    public let responseOutputTokens: Int64?
    public let responseId: String?
    public let hasUsageField: Bool
    public let hasExplicitCacheFields: Bool

    public init(
        canonicalModel: String? = nil,
        displayLabel: String? = nil,
        ttftMs: Int64? = nil,
        streamingMs: Int64? = nil,
        modelEnum: Int64? = nil,
        inputTokens: Int64 = 0,
        outputTokens: Int64 = 0,
        cacheWriteTokens: Int64 = 0,
        cacheReadTokens: Int64 = 0,
        thinkingTokens: Int64? = nil,
        responseOutputTokens: Int64? = nil,
        responseId: String? = nil,
        hasUsageField: Bool = false,
        hasExplicitCacheFields: Bool = false
    ) {
        self.canonicalModel = canonicalModel
        self.displayLabel = displayLabel
        self.ttftMs = ttftMs
        self.streamingMs = streamingMs
        self.modelEnum = modelEnum
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cacheWriteTokens = cacheWriteTokens
        self.cacheReadTokens = cacheReadTokens
        self.thinkingTokens = thinkingTokens
        self.responseOutputTokens = responseOutputTokens
        self.responseId = responseId
        self.hasUsageField = hasUsageField
        self.hasExplicitCacheFields = hasExplicitCacheFields
    }
}

/// Zero-dependency, bounds-checked pure Swift Protobuf wire-format reader with nesting-depth
/// and blob-size guards, plus Antigravity telemetry payload extractors.
public enum ProtobufWireReader: Sendable {
    public static let maxBlobSize: Int = 4 * 1024 * 1024
    public static let maxNestingDepth: Int = 16

    private static let minTimestampSeconds: Int64 = -62_135_596_800
    private static let maxTimestampSeconds: Int64 = 253_402_300_799

    /// Reads all top-level wire fields from `data` with strict bounds, varint, and depth guards.
    public static func readFields(
        from data: Data,
        maxBlobSize: Int = maxBlobSize,
        depth: Int = 0,
        maxDepth: Int = maxNestingDepth
    ) throws -> [ProtobufWireField] {
        guard depth <= maxDepth else { throw ProtobufWireError.maxNestingDepthExceeded(limit: maxDepth) }
        guard data.count <= maxBlobSize else { throw ProtobufWireError.blobTooLarge(size: data.count, limit: maxBlobSize) }

        return try data.withUnsafeBytes { rawBuffer -> [ProtobufWireField] in
            let bytes = rawBuffer.bindMemory(to: UInt8.self)
            var cursor = 0
            let count = bytes.count
            var fields: [ProtobufWireField] = []

            while cursor < count {
                let tag = try readVarint(from: bytes, cursor: &cursor)
                let wireType = UInt8(tag & 0x07)
                let rawFieldNumber = tag >> 3
                guard rawFieldNumber > 0, rawFieldNumber <= UInt64(UInt32.max) else {
                    throw ProtobufWireError.invalidTag(tag)
                }
                let fieldNumber = UInt32(rawFieldNumber)

                let value: ProtobufWireValue
                switch wireType {
                case 0:
                    value = .varint(try readVarint(from: bytes, cursor: &cursor))
                case 1:
                    guard count - cursor >= 8 else { throw ProtobufWireError.truncatedInput }
                    var fixed: UInt64 = 0
                    for i in 0..<8 { fixed |= UInt64(bytes[cursor + i]) << UInt64(i * 8) }
                    cursor += 8
                    value = .fixed64(fixed)
                case 2:
                    let length = try readVarint(from: bytes, cursor: &cursor)
                    let remaining = count - cursor
                    guard length <= UInt64(remaining) else {
                        throw ProtobufWireError.lengthExceedsBounds(length: length, remaining: remaining)
                    }
                    let intLen = Int(length)
                    let slice = (intLen > 0 && rawBuffer.baseAddress != nil)
                        ? Data(bytes: rawBuffer.baseAddress!.advanced(by: cursor), count: intLen)
                        : Data()
                    cursor += intLen
                    value = .lengthDelimited(slice)
                case 5:
                    guard count - cursor >= 4 else { throw ProtobufWireError.truncatedInput }
                    var fixed: UInt32 = 0
                    for i in 0..<4 { fixed |= UInt32(bytes[cursor + i]) << UInt32(i * 8) }
                    cursor += 4
                    value = .fixed32(fixed)
                default:
                    throw ProtobufWireError.unsupportedWireType(wireType)
                }
                fields.append(ProtobufWireField(fieldNumber: fieldNumber, value: value))
            }
            return fields
        }
    }

    /// Parses a `google.protobuf.Timestamp` message (`tag 1 = seconds`, `tag 2 = nanos`).
    public static func parseTimestamp(
        from data: Data,
        depth: Int = 0,
        maxDepth: Int = maxNestingDepth
    ) throws -> Date? {
        let fields = try readFields(from: data, depth: depth, maxDepth: maxDepth)
        var seconds: Int64 = 0, nanos: Int32 = 0
        var hasSeconds = false, hasNanos = false
        for field in fields {
            switch (field.fieldNumber, field.value) {
            case (1, .varint(let raw)): seconds = Int64(bitPattern: raw); hasSeconds = true
            case (2, .varint(let raw)): nanos = Int32(truncatingIfNeeded: raw); hasNanos = true
            default: continue
            }
        }
        guard (hasSeconds || hasNanos),
              seconds >= minTimestampSeconds, seconds <= maxTimestampSeconds,
              nanos >= 0, nanos < 1_000_000_000 else { return nil }
        return Date(timeIntervalSince1970: Double(seconds) + (Double(nanos) / 1_000_000_000.0))
    }

    /// Parses a `google.protobuf.Duration` message (`tag 1 = seconds`, `tag 2 = nanos`) into milliseconds.
    public static func parseDurationMilliseconds(
        from data: Data,
        depth: Int = 0,
        maxDepth: Int = maxNestingDepth
    ) throws -> Int64? {
        let fields = try readFields(from: data, depth: depth, maxDepth: maxDepth)
        var seconds: Int64 = 0, nanos: Int32 = 0
        for field in fields {
            switch (field.fieldNumber, field.value) {
            case (1, .varint(let raw)): seconds = Int64(bitPattern: raw)
            case (2, .varint(let raw)): nanos = Int32(truncatingIfNeeded: raw)
            default: continue
            }
        }
        guard seconds >= 0, nanos >= 0, nanos < 1_000_000_000 else { return nil }
        let (secondsMs, mulOverflow) = seconds.multipliedReportingOverflow(by: 1_000)
        guard !mulOverflow else { return nil }
        let (totalMs, addOverflow) = secondsMs.addingReportingOverflow(Int64(nanos / 1_000_000))
        return addOverflow ? nil : totalMs
    }

    /// Extracts `AntigravityStepMetadataPayload` from a `steps.metadata` protobuf blob.
    public static func parseStepMetadata(
        from data: Data,
        maxBlobSize: Int = maxBlobSize,
        maxDepth: Int = maxNestingDepth
    ) throws -> AntigravityStepMetadataPayload {
        let fields = try readFields(from: data, maxBlobSize: maxBlobSize, depth: 0, maxDepth: maxDepth)

        var timestamp: Date?
        var hasTag20 = false
        var parsedGenerationIndex: Int?
        var sourceSession: String?
        var stepUsage: AntigravityStepUsagePayload?

        for field in fields {
            switch (field.fieldNumber, field.value) {
            case (1, .lengthDelimited(let tsData)):
                if let parsed = try parseTimestamp(from: tsData, depth: 1, maxDepth: maxDepth) {
                    timestamp = parsed
                }
            case (9, .lengthDelimited(let usageData)):
                var acc = UsageFieldsAccumulator(
                    inputTokens: stepUsage?.inputTokens ?? 0,
                    outputTokens: stepUsage?.billedOutputTokens ?? 0,
                    cacheWriteTokens: stepUsage?.cacheWriteTokens ?? 0,
                    cacheReadTokens: stepUsage?.cacheReadTokens ?? 0,
                    thinkingTokens: stepUsage?.thinkingTokens,
                    responseOutputTokens: stepUsage?.responseOutputTokens,
                    hasExplicitCacheFields: stepUsage?.hasExplicitCacheFields ?? false
                )
                try parseUsageFields(from: usageData, into: &acc, maxBlobSize: maxBlobSize, depth: 1, maxDepth: maxDepth, captureGenExtras: false)
                stepUsage = AntigravityStepUsagePayload(
                    inputTokens: acc.inputTokens,
                    billedOutputTokens: acc.outputTokens,
                    cacheWriteTokens: acc.cacheWriteTokens,
                    cacheReadTokens: acc.cacheReadTokens,
                    thinkingTokens: acc.thinkingTokens,
                    responseOutputTokens: acc.responseOutputTokens,
                    hasExplicitCacheFields: acc.hasExplicitCacheFields
                )
            case (20, .lengthDelimited(let nestedData)):
                hasTag20 = true
                for nested in try readFields(from: nestedData, maxBlobSize: maxBlobSize, depth: 1, maxDepth: maxDepth) {
                    switch (nested.fieldNumber, nested.value) {
                    case (3, .varint(let raw)):
                        let signed = Int64(bitPattern: raw)
                        if signed >= 0, let intVal = Int(exactly: signed) { parsedGenerationIndex = intVal }
                    case (4, .lengthDelimited(let strData)):
                        if let decoded = decodeNonEmptyUTF8(strData) { sourceSession = decoded }
                    default: continue
                    }
                }
            default: continue
            }
        }

        return AntigravityStepMetadataPayload(
            timestamp: timestamp,
            generationIndex: hasTag20 ? (parsedGenerationIndex ?? 0) : nil,
            sourceSession: sourceSession,
            stepUsage: stepUsage
        )
    }

    /// Extracts `AntigravityGenMetadataPayload` from a `gen_metadata.data` protobuf blob.
    public static func parseGenMetadata(
        from data: Data,
        maxBlobSize: Int = maxBlobSize,
        maxDepth: Int = maxNestingDepth
    ) throws -> AntigravityGenMetadataPayload {
        let topFields = try readFields(from: data, maxBlobSize: maxBlobSize, depth: 0, maxDepth: maxDepth)

        var canonicalModel: String?
        var displayLabel: String?
        var ttftMs: Int64?
        var streamingMs: Int64?
        var hasUsageField = false
        var usage = UsageFieldsAccumulator()

        for topField in topFields {
            guard topField.fieldNumber == 1, case .lengthDelimited(let responseData) = topField.value else { continue }
            for field in try readFields(from: responseData, maxBlobSize: maxBlobSize, depth: 1, maxDepth: maxDepth) {
                switch (field.fieldNumber, field.value) {
                case (19, .lengthDelimited(let s)): if let d = decodeNonEmptyUTF8(s) { canonicalModel = d }
                case (21, .lengthDelimited(let s)): if let d = decodeNonEmptyUTF8(s) { displayLabel = d }
                case (11, .lengthDelimited(let d)): if let ms = try parseDurationMilliseconds(from: d, depth: 2, maxDepth: maxDepth) { ttftMs = ms }
                case (12, .lengthDelimited(let d)): if let ms = try parseDurationMilliseconds(from: d, depth: 2, maxDepth: maxDepth) { streamingMs = ms }
                case (4, .lengthDelimited(let usageData)):
                    hasUsageField = true
                    try parseUsageFields(from: usageData, into: &usage, maxBlobSize: maxBlobSize, depth: 2, maxDepth: maxDepth, captureGenExtras: true)
                default: continue
                }
            }
        }

        return AntigravityGenMetadataPayload(
            canonicalModel: canonicalModel,
            displayLabel: displayLabel,
            ttftMs: ttftMs,
            streamingMs: streamingMs,
            modelEnum: usage.modelEnum,
            inputTokens: usage.inputTokens,
            outputTokens: usage.outputTokens,
            cacheWriteTokens: usage.cacheWriteTokens,
            cacheReadTokens: usage.cacheReadTokens,
            thinkingTokens: usage.thinkingTokens,
            responseOutputTokens: usage.responseOutputTokens,
            responseId: usage.responseId,
            hasUsageField: hasUsageField,
            hasExplicitCacheFields: usage.hasExplicitCacheFields
        )
    }

    // MARK: - Private Shared Usage Parser & Low-Level Decoders

    private struct UsageFieldsAccumulator {
        var modelEnum: Int64?
        var inputTokens: Int64 = 0
        var outputTokens: Int64 = 0
        var cacheWriteTokens: Int64 = 0
        var cacheReadTokens: Int64 = 0
        var thinkingTokens: Int64?
        var responseOutputTokens: Int64?
        var responseId: String?
        var hasExplicitCacheFields: Bool = false
    }

    private static func parseUsageFields(
        from data: Data,
        into acc: inout UsageFieldsAccumulator,
        maxBlobSize: Int,
        depth: Int,
        maxDepth: Int,
        captureGenExtras: Bool
    ) throws {
        for field in try readFields(from: data, maxBlobSize: maxBlobSize, depth: depth, maxDepth: maxDepth) {
            switch (field.fieldNumber, field.value) {
            case (1, .varint(let raw)) where captureGenExtras:
                acc.modelEnum = Int64(bitPattern: raw)
            case (2, .varint(let raw)):
                acc.inputTokens = UsageTokenLimits.clampUnsignedVarint(raw)
            case (3, .varint(let raw)):
                acc.outputTokens = UsageTokenLimits.clampUnsignedVarint(raw)
            case (4, .varint(let raw)):
                acc.cacheWriteTokens = UsageTokenLimits.clampUnsignedVarint(raw)
                acc.hasExplicitCacheFields = true
            case (5, .varint(let raw)):
                acc.cacheReadTokens = UsageTokenLimits.clampUnsignedVarint(raw)
                acc.hasExplicitCacheFields = true
            case (6, _):
                // Vendor enum (e.g. Google=24, Anthropic=26) — NOT tokens; intentionally ignored.
                continue
            case (9, .varint(let raw)):
                acc.thinkingTokens = UsageTokenLimits.clampUnsignedVarint(raw)
            case (10, .varint(let raw)):
                acc.responseOutputTokens = UsageTokenLimits.clampUnsignedVarint(raw)
            case (11, .lengthDelimited(let idData)) where captureGenExtras:
                if let decoded = decodeNonEmptyUTF8(idData) { acc.responseId = decoded }
            default:
                continue
            }
        }
    }

    private static func readVarint(from bytes: UnsafeBufferPointer<UInt8>, cursor: inout Int) throws -> UInt64 {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        let count = bytes.count
        while true {
            guard cursor < count else { throw ProtobufWireError.truncatedInput }
            let byte = bytes[cursor]
            cursor += 1
            if shift == 63 {
                guard byte <= 0x01 else { throw ProtobufWireError.malformedVarint }
                return result | (UInt64(byte) << 63)
            }
            result |= UInt64(byte & 0x7F) << shift
            if (byte & 0x80) == 0 { return result }
            shift += 7
        }
    }

    private static func decodeNonEmptyUTF8(_ data: Data) -> String? {
        guard !data.isEmpty, let decoded = String(data: data, encoding: .utf8), !decoded.isEmpty else { return nil }
        return decoded
    }
}

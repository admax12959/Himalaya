public import Foundation

/// Output file format for structured Usage telemetry exports.
public enum UsageExportFormat: String, Sendable, Equatable, Hashable, Codable, CaseIterable, Identifiable {
    case csv, json
    public var id: String { rawValue }
    public var fileExtension: String { rawValue }
    public var mimeType: String { self == .csv ? "text/csv; charset=utf-8" : "application/json; charset=utf-8" }
}

/// Logical data scope for structured Usage telemetry exports.
public enum UsageExportScope: String, Sendable, Equatable, Hashable, Codable, CaseIterable, Identifiable {
    case requests, sessions, summary
    public var id: String { rawValue }
}

/// Immutable serialized export document ready for atomic disk persistence via `NSSavePanel`.
public struct UsageExportDocument: Sendable, Equatable, Hashable {
    public let suggestedFilename, mimeType: String
    public let data: Data
    public let rowCount: Int
    public init(suggestedFilename: String, mimeType: String, data: Data, rowCount: Int) {
        self.suggestedFilename = suggestedFilename; self.mimeType = mimeType; self.data = data; self.rowCount = rowCount
    }
}

/// Deterministic, locale-independent RFC 4180 CSV & structured JSON exporter for Usage snapshots.
///
/// Safety & performance guarantees:
/// - Formula-injection neutralization (`'` prefix) applied strictly to untrusted text fields
///   starting with `=`, `+`, `-`, `@`, `\t`, `\r` (including whitespace-prefixed formulas),
///   never corrupting signed numeric/Decimal columns.
/// - Exact `Decimal` USD strings via zero-allocation base-10 formatting (zero `Double` drift,
///   zero per-row Foundation/ICU bridging).
/// - Single-reserve-per-row raw pointer writer with MRU caches and pure-Swift UTC ISO-8601.
public enum UsageExporter {
    public static let exportSchemaVersion: Int = 2

    private static let commaByte: UInt8 = 0x2C, quoteByte: UInt8 = 0x22, apostropheByte: UInt8 = 0x27
    private static let crByte: UInt8 = 0x0D, lfByte: UInt8 = 0x0A, minusByte: UInt8 = 0x2D
    private static let dotByte: UInt8 = 0x2E, zeroByte: UInt8 = 0x30

    /// Exports a `UsageAggregateSnapshot` for the requested `(scope, format)` pair.
    public static func export(
        snapshot: UsageAggregateSnapshot, scope: UsageExportScope, format: UsageExportFormat
    ) throws -> UsageExportDocument {
        switch (format, scope) {
        case (.csv, .requests): return exportRequestsCSV(snapshot: snapshot)
        case (.csv, .sessions): return exportSessionsCSV(snapshot: snapshot)
        case (.csv, .summary): return exportSummaryCSV(snapshot: snapshot)
        case (.json, _): return try exportSnapshotJSON(snapshot: snapshot, scope: scope)
        }
    }

    /// Exports per-request ledger rows as RFC 4180 CSV with exact Decimal USD and formula-safe text fields.
    public static func exportRequestsCSV(snapshot: UsageAggregateSnapshot) -> UsageExportDocument {
        let requests = snapshot.requests
        let buf = FastByteBuffer(initialCapacity: requests.count * 260 + 512)
        buf.appendASCII("conversation_id,step_index,timestamp_utc,canonical_model,model_display_name,display_model_id,raw_model_id,effort_tier,client_surface,input_tokens,output_tokens,thinking_tokens,cache_read_tokens,cache_write_5m_tokens,cache_write_1h_tokens,total_prompt_tokens,total_tokens,cache_hit_rate,used_above_threshold,is_priced,total_cost_usd,input_cost_usd,output_cost_usd,cache_read_cost_usd,cache_write_5m_cost_usd,cache_write_1h_cost_usd,ttft_ms,streaming_ms,total_duration_ms,decode_tok_per_sec,e2e_tok_per_sec,speed_measurement_kind,speed_exclusion_reason,source,response_id\r\n")

        struct ModelColsEntry { let rawModelID, displayName, canonicalFamilyID: String; let displayModelID: String?; let bytes: [UInt8] }
        var modelEntries: [ModelColsEntry] = []; modelEntries.reserveCapacity(16); var lastModelIdx = -1
        var convIDCache: [String: [UInt8]] = [:]; convIDCache.reserveCapacity(64)
        var lastConvID = ""; var lastConvBytes: [UInt8] = []; var hasLastConv = false
        var dayCache = ISO8601DayCache()

        // Iterate via UnsafeBufferPointer + `.pointee` to avoid copying ARC-heavy UsageRequestRecord structs.
        requests.withUnsafeBufferPointer { reqBuf in
            guard let reqBase = reqBuf.baseAddress else { return }
            var rowIndex = 0
            let rowCount = reqBuf.count
            while rowIndex < rowCount {
                let rec = reqBase.advanced(by: rowIndex)
                rowIndex += 1

                let key = rec.pointee.turnKey
                let convID = key.conversationID
                let convBytes: [UInt8]
                if hasLastConv && convID == lastConvID {
                    convBytes = lastConvBytes
                } else if let cached = convIDCache[convID] {
                    convBytes = cached; lastConvID = convID; lastConvBytes = cached; hasLastConv = true
                } else {
                    let encoded = encodeCSVFieldBytes(convID, neutralizeFormula: true)
                    if convIDCache.count < 4_096 { convIDCache[convID] = encoded }
                    convBytes = encoded; lastConvID = convID; lastConvBytes = encoded; hasLastConv = true
                }

                let rawID = rec.pointee.rawModelID, dispID = rec.pointee.displayModelID
                let dispName = rec.pointee.displayName, famID = rec.pointee.canonicalFamilyID
                let modelBytes: [UInt8]
                if lastModelIdx >= 0, modelEntries[lastModelIdx].rawModelID == rawID, modelEntries[lastModelIdx].displayModelID == dispID,
                   modelEntries[lastModelIdx].displayName == dispName, modelEntries[lastModelIdx].canonicalFamilyID == famID {
                    modelBytes = modelEntries[lastModelIdx].bytes
                } else if let idx = modelEntries.firstIndex(where: {
                    $0.rawModelID == rawID && $0.displayModelID == dispID && $0.displayName == dispName && $0.canonicalFamilyID == famID
                }) {
                    lastModelIdx = idx; modelBytes = modelEntries[idx].bytes
                } else {
                    let effortRaw = ModelIDNormalizer.extractEffortTier(rawModelID: rawID, displayLabel: dispID ?? dispName).rawValue
                    let colBuf = FastByteBuffer(initialCapacity: 128)
                    appendCSVField(famID, neutralizeFormula: true, to: colBuf); colBuf.appendByte(commaByte)
                    appendCSVField(dispName, neutralizeFormula: true, to: colBuf); colBuf.appendByte(commaByte)
                    appendCSVField(rec.pointee.effectiveDisplayModelID, neutralizeFormula: true, to: colBuf); colBuf.appendByte(commaByte)
                    appendCSVField(rawID, neutralizeFormula: true, to: colBuf); colBuf.appendByte(commaByte)
                    colBuf.appendASCII(effortRaw)
                    let slice = colBuf.copyBytes()
                    lastModelIdx = modelEntries.count
                    modelEntries.append(ModelColsEntry(rawModelID: rawID, displayName: dispName, canonicalFamilyID: famID, displayModelID: dispID, bytes: slice))
                    modelBytes = slice
                }

                let respID = rec.pointee.responseID
                let cb = rec.pointee.costBreakdown
                buf.ensureCapacity(convBytes.count + modelBytes.count + (respID.map { $0.utf8.count * 2 + 4 } ?? 0) + 640)
                let out = buf.base; var pos = buf.count

                if !convBytes.isEmpty {
                    _ = memcpy(out + pos, convBytes, convBytes.count); pos += convBytes.count
                }
                out[pos] = commaByte; pos += 1; writeInt64(Int64(key.stepIndex), to: out, pos: &pos)
                out[pos] = commaByte; pos += 1
                if let ts = rec.pointee.timestamp { writeISO8601UTC(ts, dayCache: &dayCache, to: out, pos: &pos) }
                out[pos] = commaByte; pos += 1
                if !modelBytes.isEmpty {
                    _ = memcpy(out + pos, modelBytes, modelBytes.count); pos += modelBytes.count
                }
                out[pos] = commaByte; pos += 1
                let surf = surfaceToken(rec.pointee.clientSurface ?? .unknown)
                (out + pos).initialize(from: surf.utf8Start, count: surf.utf8CodeUnitCount); pos += surf.utf8CodeUnitCount
                out[pos] = commaByte; pos += 1; writeInt64(rec.pointee.inputTokens, to: out, pos: &pos)
                out[pos] = commaByte; pos += 1; writeInt64(rec.pointee.outputTokens, to: out, pos: &pos)
                out[pos] = commaByte; pos += 1; if let v = rec.pointee.thinkingTokens { writeInt64(v, to: out, pos: &pos) }
                out[pos] = commaByte; pos += 1; writeInt64(rec.pointee.cacheReadTokens, to: out, pos: &pos)
                out[pos] = commaByte; pos += 1; writeInt64(rec.pointee.cacheWrite5mTokens, to: out, pos: &pos)
                out[pos] = commaByte; pos += 1; writeInt64(rec.pointee.cacheWrite1hTokens, to: out, pos: &pos)
                out[pos] = commaByte; pos += 1; writeInt64(rec.pointee.totalPromptTokens, to: out, pos: &pos)
                out[pos] = commaByte; pos += 1; writeInt64(rec.pointee.totalTokens, to: out, pos: &pos)
                out[pos] = commaByte; pos += 1; if let v = rec.pointee.cacheHitRate { writeRate(v, to: out, pos: &pos) }
                out[pos] = commaByte; pos += 1
                if cb.usedAboveThresholdRates {
                    out[pos] = 0x74; out[pos + 1] = 0x72; out[pos + 2] = 0x75; out[pos + 3] = 0x65; pos += 4
                } else {
                    out[pos] = 0x66; out[pos + 1] = 0x61; out[pos + 2] = 0x6C; out[pos + 3] = 0x73; out[pos + 4] = 0x65; pos += 5
                }
                out[pos] = commaByte; pos += 1
                if rec.pointee.isPriced {
                    out[pos] = 0x74; out[pos + 1] = 0x72; out[pos + 2] = 0x75; out[pos + 3] = 0x65; pos += 4
                } else {
                    out[pos] = 0x66; out[pos + 1] = 0x61; out[pos + 2] = 0x6C; out[pos + 3] = 0x73; out[pos + 4] = 0x65; pos += 5
                }
                out[pos] = commaByte; pos += 1; if let v = cb.totalUSD { writeExactDecimal(v, to: out, pos: &pos) }
                out[pos] = commaByte; pos += 1; if let v = cb.inputUSD { writeExactDecimal(v, to: out, pos: &pos) }
                out[pos] = commaByte; pos += 1; if let v = cb.outputUSD { writeExactDecimal(v, to: out, pos: &pos) }
                out[pos] = commaByte; pos += 1; if let v = cb.cacheReadUSD { writeExactDecimal(v, to: out, pos: &pos) }
                out[pos] = commaByte; pos += 1; if let v = cb.cacheWrite5mUSD { writeExactDecimal(v, to: out, pos: &pos) }
                out[pos] = commaByte; pos += 1; if let v = cb.cacheWrite1hUSD { writeExactDecimal(v, to: out, pos: &pos) }
                out[pos] = commaByte; pos += 1; if let v = rec.pointee.ttftMs { writeInt64(v, to: out, pos: &pos) }
                out[pos] = commaByte; pos += 1; if let v = rec.pointee.streamingMs { writeInt64(v, to: out, pos: &pos) }
                out[pos] = commaByte; pos += 1; if let v = rec.pointee.totalDurationMs { writeInt64(v, to: out, pos: &pos) }
                out[pos] = commaByte; pos += 1; if let v = rec.pointee.decodeTokensPerSecond { writeRate(v, to: out, pos: &pos) }
                out[pos] = commaByte; pos += 1; if let v = rec.pointee.e2eTokensPerSecond { writeRate(v, to: out, pos: &pos) }
                out[pos] = commaByte; pos += 1
                let sk = speedKindToken(rec.pointee.speedMeasurementKind)
                (out + pos).initialize(from: sk.utf8Start, count: sk.utf8CodeUnitCount); pos += sk.utf8CodeUnitCount
                out[pos] = commaByte; pos += 1
                if let reason = rec.pointee.speedExclusionReason {
                    let ex = exclusionToken(reason)
                    (out + pos).initialize(from: ex.utf8Start, count: ex.utf8CodeUnitCount); pos += ex.utf8CodeUnitCount
                }
                out[pos] = commaByte; pos += 1
                let srcTok: StaticString = rec.pointee.source == .sqliteProtobuf ? "sqlite_protobuf" : "transcript_jsonl"
                (out + pos).initialize(from: srcTok.utf8Start, count: srcTok.utf8CodeUnitCount); pos += srcTok.utf8CodeUnitCount
                out[pos] = commaByte; pos += 1

                buf.count = pos
                if let respID, !respID.isEmpty { appendCSVField(respID, neutralizeFormula: true, to: buf) }
                buf.base[buf.count] = crByte; buf.base[buf.count + 1] = lfByte; buf.count += 2
            }
        }
        return csvDocument(snapshot, scope: .requests, data: buf.toData(), rowCount: requests.count)
    }

    /// Exports root session trees (including subagent amplification & workspace attribution) as RFC 4180 CSV.
    public static func exportSessionsCSV(snapshot: UsageAggregateSnapshot) -> UsageExportDocument {
        let buf = FastByteBuffer(initialCapacity: snapshot.sessionTrees.count * 260 + 512)
        var dayCache = ISO8601DayCache()
        buf.appendASCII("root_conversation_id,title,workspace_name,workspace_path,client_surface,started_at_utc,last_activity_at_utc,active_duration_seconds,request_count,root_request_count,subagent_count,subagent_request_count,total_tokens,total_prompt_tokens,total_output_tokens,total_thinking_tokens,cache_hit_rate,total_cost_usd,root_cost_usd,subagent_cost_usd,subagent_cost_share,subagent_amplification_ratio,long_context_request_count,first_long_context_step,max_prompt_tokens,primary_model,models_used\r\n")

        for t in snapshot.sessionTrees {
            appendCSVField(t.rootConversationID, neutralizeFormula: true, to: buf); buf.appendByte(commaByte)
            appendCSVField(t.title, neutralizeFormula: true, to: buf); buf.appendByte(commaByte)
            appendCSVField(t.workspaceName, neutralizeFormula: true, to: buf); buf.appendByte(commaByte)
            if let path = t.workspacePath, !path.isEmpty { appendCSVField(path, neutralizeFormula: true, to: buf) }
            buf.appendByte(commaByte); buf.appendASCII(t.clientSurface.rawValue)

            buf.ensureCapacity(512); let out = buf.base; var pos = buf.count
            writeCommaOptTimestamp(t.startedAt, dayCache: &dayCache, to: out, pos: &pos)
            writeCommaOptTimestamp(t.lastActivityAt, dayCache: &dayCache, to: out, pos: &pos)
            writeCommaOptRate(t.activeDurationSeconds, to: out, pos: &pos)
            writeCommaInt64(Int64(t.requestCount), to: out, pos: &pos); writeCommaInt64(Int64(t.rootRequestCount), to: out, pos: &pos)
            writeCommaInt64(Int64(t.subagentCount), to: out, pos: &pos); writeCommaInt64(Int64(t.subagentRequestCount), to: out, pos: &pos)
            writeCommaInt64(t.totalTokens, to: out, pos: &pos); writeCommaInt64(t.totalPromptTokens, to: out, pos: &pos)
            writeCommaInt64(t.totalOutputTokens, to: out, pos: &pos); writeCommaInt64(t.totalThinkingTokens, to: out, pos: &pos)
            writeCommaOptRate(t.cacheHitRate, to: out, pos: &pos)
            writeCommaOptDecimal(t.totalCostUSD, to: out, pos: &pos); writeCommaOptDecimal(t.rootCostUSD, to: out, pos: &pos)
            writeCommaOptDecimal(t.subagentCostUSD, to: out, pos: &pos); writeCommaOptRate(t.subagentCostShare, to: out, pos: &pos)
            writeCommaOptRate(t.subagentAmplificationRatio, to: out, pos: &pos)
            writeCommaInt64(Int64(t.longContextRequestCount), to: out, pos: &pos)
            writeCommaOptInt64(t.firstLongContextStepIndex.map(Int64.init), to: out, pos: &pos)
            writeCommaInt64(t.maxPromptTokens, to: out, pos: &pos)
            out[pos] = commaByte; pos += 1; buf.count = pos

            appendCSVField(t.primaryModelName, neutralizeFormula: true, to: buf); buf.appendByte(commaByte)
            appendCSVField(t.modelsUsed.joined(separator: "; "), neutralizeFormula: true, to: buf)
            buf.appendCRLF()
        }
        return csvDocument(snapshot, scope: .sessions, data: buf.toData(), rowCount: snapshot.sessionTrees.count)
    }

    /// Exports high-level FinOps + attribution summary metrics as RFC 4180 CSV.
    public static func exportSummaryCSV(snapshot: UsageAggregateSnapshot) -> UsageExportDocument {
        let estimatedRows = 1 + snapshot.workspaces.count + snapshot.effortTiers.count + snapshot.clientSurfaces.count
        let buf = FastByteBuffer(initialCapacity: estimatedRows * 96 + 128)
        buf.appendASCII("section,key,requests,total_tokens,estimated_cost_usd,cache_net_savings_usd,cost_share\r\n")

        @inline(__always)
        func writeRow(_ section: String, _ key: String, csvEscapeKey: Bool = false, reqs: Int, tokens: Int64, cost: Decimal, savings: Decimal, share: Double) {
            buf.appendASCII(section)
            if csvEscapeKey { appendCSVField(key, neutralizeFormula: true, to: buf) } else { buf.appendASCII(key) }
            buf.ensureCapacity(160)
            let out = buf.base; var pos = buf.count
            writeCommaInt64(Int64(reqs), to: out, pos: &pos); writeCommaInt64(tokens, to: out, pos: &pos)
            writeCommaOptDecimal(cost, to: out, pos: &pos); writeCommaOptDecimal(savings, to: out, pos: &pos)
            writeCommaOptRate(share, to: out, pos: &pos)
            out[pos] = crByte; out[pos + 1] = lfByte; buf.count = pos + 2
        }

        writeRow("overall,", timeRangeSlug(snapshot.timeRange), reqs: snapshot.totalRequests, tokens: snapshot.totalTokens,
                 cost: snapshot.totalCostUSD, savings: snapshot.finOps.cacheNetSavingsUSD, share: 1.0)
        for ws in snapshot.workspaces {
            writeRow("workspace,", ws.displayName, csvEscapeKey: true, reqs: ws.requestCount, tokens: ws.totalTokens,
                     cost: ws.totalCostUSD, savings: ws.cacheNetSavingsUSD, share: ws.costShare)
        }
        for e in snapshot.effortTiers {
            writeRow("effort_tier,", e.tier.rawValue, reqs: e.requestCount, tokens: e.totalTokens,
                     cost: e.estimatedCostUSD, savings: e.cacheNetSavingsUSD, share: e.costShare)
        }
        for s in snapshot.clientSurfaces {
            writeRow("client_surface,", s.surface.rawValue, reqs: s.requestCount, tokens: s.totalTokens,
                     cost: s.estimatedCostUSD, savings: s.cacheNetSavingsUSD, share: s.costShare)
        }
        return csvDocument(snapshot, scope: .summary, data: buf.toData(), rowCount: estimatedRows)
    }

    private static func csvDocument(_ s: UsageAggregateSnapshot, scope: UsageExportScope, data: Data, rowCount: Int) -> UsageExportDocument {
        UsageExportDocument(suggestedFilename: makeSuggestedFilename(snapshot: s, scope: scope, format: .csv),
                            mimeType: UsageExportFormat.csv.mimeType, data: data, rowCount: rowCount)
    }

    /// Exports structured pretty-printed sorted-keys JSON for the requested scope.
    public static func exportSnapshotJSON(
        snapshot: UsageAggregateSnapshot,
        scope: UsageExportScope = .summary
    ) throws -> UsageExportDocument {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .custom { date, enc in
            var container = enc.singleValueContainer()
            try container.encode(formatISO8601UTC(date))
        }
        let (data, rowCount): (Data, Int) = switch scope {
        case .summary:
            (try encoder.encode(SummaryJSONPayload(snapshot: snapshot)), snapshot.sessionTrees.count + snapshot.models.count + snapshot.workspaces.count)
        case .requests:
            (try encoder.encode(RequestsJSONPayload(schemaVersion: exportSchemaVersion, scope: .requests, generatedAt: snapshot.generatedAt,
                                                    timeRange: snapshot.timeRange, totalRequests: snapshot.requests.count, requests: snapshot.requests)),
             snapshot.requests.count)
        case .sessions:
            (try encoder.encode(SessionsJSONPayload(schemaVersion: exportSchemaVersion, scope: .sessions, generatedAt: snapshot.generatedAt,
                                                    timeRange: snapshot.timeRange, metadataAvailability: snapshot.metadataAvailability,
                                                    totalSessions: snapshot.sessionTrees.count, sessionTrees: snapshot.sessionTrees)),
             snapshot.sessionTrees.count)
        }
        return UsageExportDocument(
            suggestedFilename: makeSuggestedFilename(snapshot: snapshot, scope: scope, format: .json),
            mimeType: UsageExportFormat.json.mimeType, data: data, rowCount: rowCount
        )
    }

    // MARK: - RFC 4180 CSV & Formatting Primitives

    /// Neutralizes spreadsheet formula injection on untrusted text fields starting with `=`, `+`, `-`, `@`, `\t`, or `\r`
    /// (including whitespace-prefixed formulas).
    public static func sanitizeCSVText(_ value: String) -> String {
        var copy = value
        return copy.withUTF8 { needsFormulaNeutralization($0) } ? ("'" + value) : value
    }

    /// Encodes a single RFC 4180 CSV field, applying formula neutralization when `neutralizeFormula == true`.
    public static func encodeCSVField(_ raw: String, neutralizeFormula: Bool) -> String {
        String(decoding: encodeCSVFieldBytes(raw, neutralizeFormula: neutralizeFormula), as: UTF8.self)
    }

    /// Exact POSIX base-10 string representation of a `Decimal` (zero `Double` rounding drift, locale-independent).
    public static func formatExactDecimal(_ value: Decimal) -> String {
        let buf = FastByteBuffer(initialCapacity: 128)
        var pos = 0; writeExactDecimal(value, to: buf.base, pos: &pos); buf.count = pos
        return String(decoding: buf.copyBytes(), as: UTF8.self)
    }

    /// Pure-Swift UTC ISO-8601 formatter (`YYYY-MM-DDTHH:MM:SSZ`) with zero ICU allocation.
    public static func formatISO8601UTC(_ date: Date) -> String {
        let buf = FastByteBuffer(initialCapacity: 24)
        var dayCache = ISO8601DayCache(); var pos = 0
        writeISO8601UTC(date, dayCache: &dayCache, to: buf.base, pos: &pos); buf.count = pos
        return String(decoding: buf.copyBytes(), as: UTF8.self)
    }

    // MARK: - Fast Raw Byte Buffer & Zero-Call-Overhead Pointer Writers

    private struct ISO8601DayCache {
        var valid = false; var unixDays: Int64 = 0
        var y0: UInt8 = 0, y1: UInt8 = 0, y2: UInt8 = 0, y3: UInt8 = 0, m0: UInt8 = 0, m1: UInt8 = 0, d0: UInt8 = 0, d1: UInt8 = 0
    }

    private final class FastByteBuffer {
        var base: UnsafeMutablePointer<UInt8>; var count = 0; var capacity: Int
        init(initialCapacity: Int) { capacity = max(64, initialCapacity); base = .allocate(capacity: capacity) }
        deinit { base.deallocate() }
        @inline(__always) func ensureCapacity(_ add: Int) { if count + add > capacity { grow(toAtLeast: count + add) } }
        private func grow(toAtLeast needed: Int) {
            var newCap = capacity * 2; while newCap < needed { newCap *= 2 }
            let newBase = UnsafeMutablePointer<UInt8>.allocate(capacity: newCap)
            if count > 0 { newBase.initialize(from: base, count: count) }
            base.deallocate(); base = newBase; capacity = newCap
        }
        @inline(__always) func appendByte(_ byte: UInt8) { ensureCapacity(1); base[count] = byte; count += 1 }
        @inline(__always) func appendCRLF() { ensureCapacity(2); base[count] = crByte; base[count + 1] = lfByte; count += 2 }
        @inline(__always) func appendASCII(_ string: String) {
            var copy = string
            copy.withUTF8 { src in
                guard src.count > 0, let srcBase = src.baseAddress else { return }
                ensureCapacity(src.count); (base + count).initialize(from: srcBase, count: src.count); count += src.count
            }
        }
        func copyBytes() -> [UInt8] { count > 0 ? Array(UnsafeBufferPointer(start: base, count: count)) : [] }
        func toData() -> Data { Data(bytes: base, count: count) }
    }

    private static func surfaceToken(_ surface: UsageClientSurface) -> StaticString {
        switch surface {
        case .antigravity: "antigravity"; case .antigravityCLI: "antigravity-cli"
        case .antigravityIDE: "antigravity-ide"; case .antigravityACP: "antigravity-acp"; case .unknown: "unknown"
        }
    }

    private static func speedKindToken(_ kind: UsageSpeedMeasurementKind) -> StaticString {
        switch kind { case .exactDecode: "exactDecode"; case .bufferedE2E: "bufferedE2E"; case .unmeasured: "unmeasured" }
    }

    private static func exclusionToken(_ reason: UsageSpeedExclusionReason) -> StaticString {
        switch reason {
        case .noNativeTiming: "noNativeTiming"; case .missingTimingComponent: "missingTimingComponent"
        case .tooFewOutputTokens: "tooFewOutputTokens"; case .tooShortStreamingDuration: "tooShortStreamingDuration"
        case .implausibleBurstSpike: "implausibleBurstSpike"; case .stalledDuration: "stalledDuration"
        case .sharedGenerationTiming: "sharedGenerationTiming"
        }
    }

    @inline(__always) private static func writeCommaInt64(_ v: Int64, to out: UnsafeMutablePointer<UInt8>, pos: inout Int) {
        out[pos] = commaByte; pos += 1; writeInt64(v, to: out, pos: &pos)
    }
    @inline(__always) private static func writeCommaOptInt64(_ v: Int64?, to out: UnsafeMutablePointer<UInt8>, pos: inout Int) {
        out[pos] = commaByte; pos += 1; if let v { writeInt64(v, to: out, pos: &pos) }
    }
    @inline(__always) private static func writeCommaOptDecimal(_ v: Decimal?, to out: UnsafeMutablePointer<UInt8>, pos: inout Int) {
        out[pos] = commaByte; pos += 1; if let v { writeExactDecimal(v, to: out, pos: &pos) }
    }
    @inline(__always) private static func writeCommaOptRate(_ v: Double?, to out: UnsafeMutablePointer<UInt8>, pos: inout Int) {
        out[pos] = commaByte; pos += 1; if let v { writeRate(v, to: out, pos: &pos) }
    }
    @inline(__always) private static func writeCommaOptTimestamp(_ d: Date?, dayCache: inout ISO8601DayCache, to out: UnsafeMutablePointer<UInt8>, pos: inout Int) {
        out[pos] = commaByte; pos += 1; if let d { writeISO8601UTC(d, dayCache: &dayCache, to: out, pos: &pos) }
    }

    @inline(__always)
    private static func needsFormulaNeutralization(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        guard bytes.count > 0 else { return false }
        let first = bytes[0]
        if first == 0x3D || first == 0x2B || first == 0x2D || first == 0x40 || first == 0x09 || first == 0x0D { return true }
        for i in 0..<bytes.count {
            let b = bytes[i]
            if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0B || b == 0x0C || b == 0x0D { continue }
            return b == 0x3D || b == 0x2B || b == 0x2D || b == 0x40
        }
        return false
    }

    private static func encodeCSVFieldBytes(_ raw: String, neutralizeFormula: Bool) -> [UInt8] {
        let buf = FastByteBuffer(initialCapacity: raw.utf8.count + 8)
        appendCSVField(raw, neutralizeFormula: neutralizeFormula, to: buf)
        return buf.copyBytes()
    }

    @inline(__always)
    private static func appendCSVField(_ raw: String, neutralizeFormula: Bool, to buf: FastByteBuffer) {
        var copy = raw
        copy.withUTF8 { src in
            let n = src.count; guard n > 0 else { return }
            let addPrefix = neutralizeFormula && needsFormulaNeutralization(src)
            var needsQuotes = false
            for i in 0..<n { let b = src[i]; if b == commaByte || b == quoteByte || b == lfByte || b == crByte { needsQuotes = true; break } }
            if !needsQuotes {
                buf.ensureCapacity(n + (addPrefix ? 1 : 0))
                if addPrefix { buf.base[buf.count] = apostropheByte; buf.count += 1 }
                if let srcBase = src.baseAddress { (buf.base + buf.count).initialize(from: srcBase, count: n); buf.count += n }
                return
            }
            buf.ensureCapacity(n * 2 + 3)
            let out = buf.base; var pos = buf.count
            out[pos] = quoteByte; pos += 1
            if addPrefix { out[pos] = apostropheByte; pos += 1 }
            for j in 0..<n {
                let b = src[j]
                if b == quoteByte { out[pos] = quoteByte; out[pos + 1] = quoteByte; pos += 2 } else { out[pos] = b; pos += 1 }
            }
            out[pos] = quoteByte; buf.count = pos + 1
        }
    }

    private static let twoDigitASCII: StaticString =
        "00010203040506070809101112131415161718192021222324252627282930313233343536373839404142434445464748495051525354555657585960616263646566676869707172737475767778798081828384858687888990919293949596979899"

    /// Zero-Foundation exact base-10 `Decimal` serializer writing directly into `out[pos...]`.
    /// Caller guarantees at least 80 bytes of free capacity at `out + pos`.
    @inline(__always)
    private static func writeExactDecimal(_ value: Decimal, to out: UnsafeMutablePointer<UInt8>, pos: inout Int) {
        let length = Int(value._length)
        if length == 0 { out[pos] = zeroByte; pos += 1; return }
        let exp = Int(value._exponent)
        guard length <= 4, exp >= -24, exp <= 18 else {
            var copy = value; var fallback = NSDecimalString(&copy, nil)
            fallback.withUTF8 { if $0.count > 0, let b = $0.baseAddress { (out + pos).initialize(from: b, count: $0.count); pos += $0.count } }
            return
        }
        let m = value._mantissa
        var mantissa = UInt64(m.0)
        if length >= 2 { mantissa |= UInt64(m.1) << 16 }
        if length >= 3 { mantissa |= UInt64(m.2) << 32 }
        if length >= 4 { mantissa |= UInt64(m.3) << 48 }
        if mantissa == 0 { out[pos] = zeroByte; pos += 1; return }
        if value._isNegative != 0 { out[pos] = minusByte; pos += 1 }

        let tbl = twoDigitASCII.utf8Start
        var fracDigits = exp < 0 ? -exp : 0
        var n = mantissa
        while fracDigits >= 2 && (n % 100) == 0 { n /= 100; fracDigits -= 2 }
        if fracDigits > 0 && (n % 10) == 0 { n /= 10; fracDigits -= 1 }

        // Write digits backwards in 2-digit chunks at `out[end ..< pos+40]` — already in forward order!
        let endAnchor = pos + 40
        var end = endAnchor
        while n >= 100 {
            let q = n / 100
            let idx = Int(n &- q &* 100) &<< 1
            end -= 2
            out[end] = tbl[idx]; out[end + 1] = tbl[idx + 1]
            n = q
        }
        if n >= 10 {
            let idx = Int(n) &<< 1
            end -= 2
            out[end] = tbl[idx]; out[end + 1] = tbl[idx + 1]
        } else {
            end -= 1
            out[end] = zeroByte &+ UInt8(n)
        }
        let digitCount = endAnchor - end

        if exp >= 0 {
            _ = memmove(out + pos, out + end, digitCount); pos += digitCount
            if exp > 0 { _ = memset(out + pos, 0x30, exp); pos += exp }
            return
        }
        if fracDigits == 0 {
            _ = memmove(out + pos, out + end, digitCount); pos += digitCount
            return
        }
        if digitCount <= fracDigits {
            let leadingZeros = fracDigits - digitCount
            out[pos] = zeroByte; out[pos + 1] = dotByte; pos += 2
            if leadingZeros > 0 { _ = memset(out + pos, 0x30, leadingZeros); pos += leadingZeros }
            _ = memmove(out + pos, out + end, digitCount); pos += digitCount
        } else {
            let intCount = digitCount - fracDigits
            _ = memmove(out + pos, out + end, intCount)
            out[pos + intCount] = dotByte
            _ = memmove(out + pos + intCount + 1, out + end + intCount, fracDigits)
            pos += digitCount + 1
        }
    }

    @inline(__always)
    private static func writeInt64(_ value: Int64, to out: UnsafeMutablePointer<UInt8>, pos: inout Int) {
        if value == 0 { out[pos] = zeroByte; pos += 1; return }
        var n: UInt64
        if value < 0 { out[pos] = minusByte; pos += 1; n = value.magnitude } else { n = UInt64(value) }
        if n < 10 { out[pos] = zeroByte &+ UInt8(n); pos += 1; return }
        let tbl = twoDigitASCII.utf8Start
        if n < 100 {
            let idx = Int(n) &<< 1
            out[pos] = tbl[idx]; out[pos + 1] = tbl[idx + 1]; pos += 2
            return
        }
        let endAnchor = pos + 24
        var end = endAnchor
        while n >= 100 {
            let q = n / 100
            let idx = Int(n &- q &* 100) &<< 1
            end -= 2
            out[end] = tbl[idx]; out[end + 1] = tbl[idx + 1]
            n = q
        }
        if n >= 10 {
            let idx = Int(n) &<< 1
            end -= 2
            out[end] = tbl[idx]; out[end + 1] = tbl[idx + 1]
        } else {
            end -= 1
            out[end] = zeroByte &+ UInt8(n)
        }
        let count = endAnchor - end
        _ = memmove(out + pos, out + end, count)
        pos += count
    }

    @inline(__always) private static func floorDiv(_ a: Int64, _ b: Int64) -> Int64 {
        let q = a / b, r = a % b; return (r != 0 && ((r < 0) != (b < 0))) ? (q - 1) : q
    }

    private static func civilDateFromUnixDays(_ z: Int64) -> (year: Int, month: Int, day: Int) {
        let zShifted = z + 719_468, era = floorDiv(zShifted, 146_097), doe = zShifted - era * 146_097
        let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365
        let y = yoe + era * 400, doy = doe - (365 * yoe + yoe / 4 - yoe / 100), mp = (5 * doy + 2) / 153
        let d = Int(doy - (153 * mp + 2) / 5 + 1), m = Int(mp + (mp < 10 ? 3 : -9))
        return (Int(y) + (m <= 2 ? 1 : 0), m, d)
    }

    @inline(__always)
    private static func writeISO8601UTC(_ date: Date, dayCache: inout ISO8601DayCache, to out: UnsafeMutablePointer<UInt8>, pos: inout Int) {
        let t = date.timeIntervalSince1970; guard t.isFinite else { return }
        let secs = Int64(floor(min(max(t, -62_135_596_800.0), 253_402_300_799.0)))
        let days = floorDiv(secs, 86_400); var rem = secs - days * 86_400; if rem < 0 { rem += 86_400 }

        if !dayCache.valid || dayCache.unixDays != days {
            let (year, month, day) = civilDateFromUnixDays(days); let y = min(max(year, 0), 9_999)
            dayCache.valid = true; dayCache.unixDays = days
            dayCache.y0 = zeroByte &+ UInt8(y / 1_000); dayCache.y1 = zeroByte &+ UInt8((y / 100) % 10)
            dayCache.y2 = zeroByte &+ UInt8((y / 10) % 10); dayCache.y3 = zeroByte &+ UInt8(y % 10)
            dayCache.m0 = zeroByte &+ UInt8(month / 10); dayCache.m1 = zeroByte &+ UInt8(month % 10)
            dayCache.d0 = zeroByte &+ UInt8(day / 10); dayCache.d1 = zeroByte &+ UInt8(day % 10)
        }
        let hour = Int(rem / 3_600), minSec = Int(rem % 3_600), minute = minSec / 60, second = minSec % 60
        let tbl = twoDigitASCII.utf8Start, hIdx = hour &<< 1, mIdx = minute &<< 1, sIdx = second &<< 1, p = pos
        out[p] = dayCache.y0; out[p + 1] = dayCache.y1; out[p + 2] = dayCache.y2; out[p + 3] = dayCache.y3
        out[p + 4] = minusByte; out[p + 5] = dayCache.m0; out[p + 6] = dayCache.m1
        out[p + 7] = minusByte; out[p + 8] = dayCache.d0; out[p + 9] = dayCache.d1; out[p + 10] = 0x54
        out[p + 11] = tbl[hIdx]; out[p + 12] = tbl[hIdx + 1]; out[p + 13] = 0x3A
        out[p + 14] = tbl[mIdx]; out[p + 15] = tbl[mIdx + 1]; out[p + 16] = 0x3A
        out[p + 17] = tbl[sIdx]; out[p + 18] = tbl[sIdx + 1]; out[p + 19] = 0x5A
        pos = p + 20
    }

    @inline(__always)
    private static func writeRate(_ value: Double, to out: UnsafeMutablePointer<UInt8>, pos: inout Int) {
        guard value.isFinite else { return }
        let scaledDouble = (value * 10_000.0).rounded()
        guard abs(scaledDouble) < Double(Int64.max / 2) else { return }
        let scaled = Int64(scaledDouble); if scaled < 0 { out[pos] = minusByte; pos += 1 }
        let absVal = scaled < 0 ? -scaled : scaled; writeInt64(absVal / 10_000, to: out, pos: &pos)
        let frac = Int(absVal % 10_000), tbl = twoDigitASCII.utf8Start, hi = (frac / 100) &<< 1, lo = (frac % 100) &<< 1, p = pos
        out[p] = dotByte; out[p + 1] = tbl[hi]; out[p + 2] = tbl[hi + 1]; out[p + 3] = tbl[lo]; out[p + 4] = tbl[lo + 1]; pos = p + 5
    }

    private static func timeRangeSlug(_ range: UsageTimeRange) -> String {
        switch range { case .day24h: "24h"; case .days7: "7d"; case .days30: "30d"; case .all: "all" }
    }

    private static func makeSuggestedFilename(snapshot: UsageAggregateSnapshot, scope: UsageExportScope, format: UsageExportFormat) -> String {
        let t = snapshot.generatedAt.timeIntervalSince1970
        let secs = Int64(floor(t.isFinite ? min(max(t, -62_135_596_800.0), 253_402_300_799.0) : 0))
        let (year, month, day) = civilDateFromUnixDays(floorDiv(secs, 86_400))
        let y = min(max(year, 0), 9_999)
        let digits: [UInt8] = [
            zeroByte &+ UInt8(y / 1_000), zeroByte &+ UInt8((y / 100) % 10),
            zeroByte &+ UInt8((y / 10) % 10), zeroByte &+ UInt8(y % 10),
            zeroByte &+ UInt8(month / 10), zeroByte &+ UInt8(month % 10),
            zeroByte &+ UInt8(day / 10), zeroByte &+ UInt8(day % 10)
        ]
        return "himalaya-usage-\(scope.rawValue)-\(timeRangeSlug(snapshot.timeRange))-\(String(decoding: digits, as: UTF8.self)).\(format.fileExtension)"
    }

    /// Compact summary-level session tree representation (omitting per-step trajectories).
    private struct SessionOverviewJSON: Encodable {
        let rootConversationID, title, workspaceName, primaryModelFamilyID, primaryModelName: String
        let workspacePath: String?; let clientSurface: UsageClientSurface; let startedAt, lastActivityAt: Date?
        let activeDurationSeconds: TimeInterval
        let requestCount, rootRequestCount, subagentCount, subagentRequestCount, longContextRequestCount, stepCount: Int
        let firstLongContextStepIndex: Int?
        let totalTokens, totalPromptTokens, totalOutputTokens, totalThinkingTokens, maxPromptTokens: Int64
        let cacheHitRate, subagentAmplificationRatio: Double?; let subagentCostShare: Double
        let totalCostUSD, rootCostUSD, subagentCostUSD: Decimal
        let modelsUsed: [String]; let subagents: [UsageSubagentNode]

        init(from t: UsageSessionTreeSummary) {
            rootConversationID = t.rootConversationID; title = t.title; workspaceName = t.workspaceName
            workspacePath = t.workspacePath; clientSurface = t.clientSurface
            startedAt = t.startedAt; lastActivityAt = t.lastActivityAt; activeDurationSeconds = t.activeDurationSeconds
            requestCount = t.requestCount; rootRequestCount = t.rootRequestCount
            subagentCount = t.subagentCount; subagentRequestCount = t.subagentRequestCount
            totalTokens = t.totalTokens; totalPromptTokens = t.totalPromptTokens
            totalOutputTokens = t.totalOutputTokens; totalThinkingTokens = t.totalThinkingTokens
            cacheHitRate = t.cacheHitRate; totalCostUSD = t.totalCostUSD; rootCostUSD = t.rootCostUSD
            subagentCostUSD = t.subagentCostUSD; subagentCostShare = t.subagentCostShare
            subagentAmplificationRatio = t.subagentAmplificationRatio; longContextRequestCount = t.longContextRequestCount
            firstLongContextStepIndex = t.firstLongContextStepIndex; maxPromptTokens = t.maxPromptTokens
            primaryModelFamilyID = t.primaryModelFamilyID; primaryModelName = t.primaryModelName
            modelsUsed = t.modelsUsed; subagents = t.subagents; stepCount = t.stepTrajectory.count
        }
    }

    private struct SummaryJSONPayload: Encodable {
        let schemaVersion: Int; let scope: UsageExportScope; let generatedAt: Date; let timeRange: UsageTimeRange
        let metadataAvailability: UsageMetadataAvailability; let pricingCoverage: UsagePricingCoverageState
        let totalRequests, pricedRequests, unpricedRequests: Int
        let totalTokens, totalInputTokens, totalOutputTokens, totalThinkingTokens, totalCacheReadTokens, totalCacheWriteTokens: Int64
        let totalCostUSD: String
        let overallCacheHitRate, weightedDecodeTokensPerSecond, weightedE2ETokensPerSecond, medianTTFTMs: Double?
        let finOps: UsageFinOpsSummary; let rolling5hBurnRate: UsageBurnRateState
        let models: [ModelUsageSummary]; let workspaces: [UsageWorkspaceSummary]
        let effortTiers: [UsageEffortSummary]; let clientSurfaces: [UsageClientSurfaceSummary]
        let sessionTrees: [SessionOverviewJSON]; let dailyBuckets: [DailyUsageBucket]
        let activityMatrix: UsageActivityMatrixSnapshot; let calendarHeatmap: UsageCalendarHeatmapSnapshot

        init(snapshot s: UsageAggregateSnapshot) {
            schemaVersion = exportSchemaVersion; scope = .summary; generatedAt = s.generatedAt; timeRange = s.timeRange
            metadataAvailability = s.metadataAvailability; pricingCoverage = s.pricingCoverage
            totalRequests = s.totalRequests; pricedRequests = s.pricedRequests; unpricedRequests = s.unpricedRequests
            totalTokens = s.totalTokens; totalInputTokens = s.totalInputTokens; totalOutputTokens = s.totalOutputTokens
            totalThinkingTokens = s.totalThinkingTokens; totalCacheReadTokens = s.totalCacheReadTokens
            totalCacheWriteTokens = s.totalCacheWriteTokens; totalCostUSD = formatExactDecimal(s.totalCostUSD)
            overallCacheHitRate = s.overallCacheHitRate; weightedDecodeTokensPerSecond = s.weightedDecodeTokensPerSecond
            weightedE2ETokensPerSecond = s.weightedE2ETokensPerSecond; medianTTFTMs = s.medianTTFTMs
            finOps = s.finOps; rolling5hBurnRate = s.rolling5hBurnRate; models = s.models; workspaces = s.workspaces
            effortTiers = s.effortTiers; clientSurfaces = s.clientSurfaces
            sessionTrees = s.sessionTrees.map(SessionOverviewJSON.init(from:))
            dailyBuckets = s.dailyBuckets; activityMatrix = s.activityMatrix; calendarHeatmap = s.calendarHeatmap
        }
    }

    private struct RequestsJSONPayload: Encodable {
        let schemaVersion: Int; let scope: UsageExportScope; let generatedAt: Date
        let timeRange: UsageTimeRange; let totalRequests: Int; let requests: [UsageRequestRecord]
    }

    private struct SessionsJSONPayload: Encodable {
        let schemaVersion: Int; let scope: UsageExportScope; let generatedAt: Date; let timeRange: UsageTimeRange
        let metadataAvailability: UsageMetadataAvailability; let totalSessions: Int; let sessionTrees: [UsageSessionTreeSummary]
    }
}

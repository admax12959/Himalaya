public import Foundation

/// Output file format for structured Usage telemetry exports.
public enum UsageExportFormat: String, Sendable, Equatable, Hashable, Codable, CaseIterable, Identifiable {
    case csv
    case json

    public var id: String { rawValue }

    public var fileExtension: String { rawValue }

    public var mimeType: String {
        switch self {
        case .csv:
            return "text/csv; charset=utf-8"
        case .json:
            return "application/json; charset=utf-8"
        }
    }
}

/// Logical data scope for structured Usage telemetry exports.
public enum UsageExportScope: String, Sendable, Equatable, Hashable, Codable, CaseIterable, Identifiable {
    case requests
    case sessions
    case summary

    public var id: String { rawValue }
}

/// Immutable serialized export document ready for atomic disk persistence via `NSSavePanel`.
public struct UsageExportDocument: Sendable, Equatable, Hashable {
    public let suggestedFilename: String
    public let mimeType: String
    public let data: Data
    public let rowCount: Int

    public init(
        suggestedFilename: String,
        mimeType: String,
        data: Data,
        rowCount: Int
    ) {
        self.suggestedFilename = suggestedFilename
        self.mimeType = mimeType
        self.data = data
        self.rowCount = rowCount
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

    private static let commaByte: UInt8 = 0x2C // ','
    private static let quoteByte: UInt8 = 0x22 // '"'
    private static let apostropheByte: UInt8 = 0x27 // '\''
    private static let crByte: UInt8 = 0x0D // '\r'
    private static let lfByte: UInt8 = 0x0A // '\n'
    private static let minusByte: UInt8 = 0x2D // '-'
    private static let dotByte: UInt8 = 0x2E // '.'
    private static let zeroByte: UInt8 = 0x30 // '0'

    private static let bytesAntigravity: [UInt8] = Array("antigravity".utf8)
    private static let bytesAntigravityCLI: [UInt8] = Array("antigravity-cli".utf8)
    private static let bytesAntigravityIDE: [UInt8] = Array("antigravity-ide".utf8)
    private static let bytesAntigravityACP: [UInt8] = Array("antigravity-acp".utf8)
    private static let bytesUnknownSurface: [UInt8] = Array("unknown".utf8)
    private static let bytesSqliteSource: [UInt8] = Array("sqlite_protobuf".utf8)
    private static let bytesJsonlSource: [UInt8] = Array("transcript_jsonl".utf8)
    private static let bytesTrue: [UInt8] = Array("true".utf8)
    private static let bytesFalse: [UInt8] = Array("false".utf8)
    private static let bytesSpeedExactDecode: [UInt8] = Array("exactDecode".utf8)
    private static let bytesSpeedBufferedE2E: [UInt8] = Array("bufferedE2E".utf8)
    private static let bytesSpeedUnmeasured: [UInt8] = Array("unmeasured".utf8)
    private static let bytesExclNoNativeTiming: [UInt8] = Array("noNativeTiming".utf8)
    private static let bytesExclMissingTimingComponent: [UInt8] = Array("missingTimingComponent".utf8)
    private static let bytesExclTooFewOutputTokens: [UInt8] = Array("tooFewOutputTokens".utf8)
    private static let bytesExclTooShortStreamingDuration: [UInt8] = Array("tooShortStreamingDuration".utf8)
    private static let bytesExclImplausibleBurstSpike: [UInt8] = Array("implausibleBurstSpike".utf8)
    private static let bytesExclStalledDuration: [UInt8] = Array("stalledDuration".utf8)
    private static let bytesExclSharedGenerationTiming: [UInt8] = Array("sharedGenerationTiming".utf8)

    /// Exports a `UsageAggregateSnapshot` for the requested `(scope, format)` pair.
    public static func export(
        snapshot: UsageAggregateSnapshot,
        scope: UsageExportScope,
        format: UsageExportFormat
    ) throws -> UsageExportDocument {
        switch format {
        case .csv:
            switch scope {
            case .requests:
                return exportRequestsCSV(snapshot: snapshot)
            case .sessions:
                return exportSessionsCSV(snapshot: snapshot)
            case .summary:
                return exportSummaryCSV(snapshot: snapshot)
            }
        case .json:
            return try exportSnapshotJSON(snapshot: snapshot, scope: scope)
        }
    }

    /// Exports per-request ledger rows as RFC 4180 CSV with exact Decimal USD and formula-safe text fields.
    public static func exportRequestsCSV(snapshot: UsageAggregateSnapshot) -> UsageExportDocument {
        let requests = snapshot.requests
        let buf = FastByteBuffer(initialCapacity: requests.count * 260 + 512)

        let header = "conversation_id,step_index,timestamp_utc,canonical_model,model_display_name,display_model_id,raw_model_id,effort_tier,client_surface,input_tokens,output_tokens,thinking_tokens,cache_read_tokens,cache_write_5m_tokens,cache_write_1h_tokens,total_prompt_tokens,total_tokens,cache_hit_rate,used_above_threshold,is_priced,total_cost_usd,input_cost_usd,output_cost_usd,cache_read_cost_usd,cache_write_5m_cost_usd,cache_write_1h_cost_usd,ttft_ms,streaming_ms,total_duration_ms,decode_tok_per_sec,e2e_tok_per_sec,speed_measurement_kind,speed_exclusion_reason,source,response_id\r\n"
        buf.appendASCII(header)

        // Flat small-array cache for repeating model metadata columns (avoids 4-String hashing per row).
        struct ModelColsEntry {
            let rawModelID: String
            let displayName: String
            let displayModelID: String?
            let canonicalFamilyID: String
            let bytes: [UInt8]
        }
        var modelEntries: [ModelColsEntry] = []
        modelEntries.reserveCapacity(16)
        var lastModelIndex: Int = -1

        // MRU + bounded Dictionary cache for repeating conversation IDs.
        var convIDCache: [String: [UInt8]] = [:]
        convIDCache.reserveCapacity(64)
        var lastConvID: String = ""
        var lastConvBytes: [UInt8] = []
        var hasLastConv = false

        // Single-entry UTC day prefix cache (`YYYY-MM-DD`) so `civilDateFromUnixDays` runs once per day.
        var dayCache = ISO8601DayCache()

        // Iterate via UnsafeBufferPointer + `.pointee.<field>` to avoid copying ARC-heavy UsageRequestRecord
        // structs (~400k String retain/release ops eliminated on 20k rows in Debug -Onone).
        requests.withUnsafeBufferPointer { reqBuf in
            guard let reqBase = reqBuf.baseAddress else { return }
            let reqCount = reqBuf.count
            var rowIndex = 0
            while rowIndex < reqCount {
                let recPtr = reqBase.advanced(by: rowIndex)
                rowIndex += 1

                let convID = recPtr.pointee.turnKey.conversationID
                let convBytes: [UInt8]
                if hasLastConv && convID == lastConvID {
                    convBytes = lastConvBytes
                } else if let cached = convIDCache[convID] {
                    convBytes = cached
                    lastConvID = convID
                    lastConvBytes = cached
                    hasLastConv = true
                } else {
                    let encoded = encodeCSVFieldBytes(convID, neutralizeFormula: true)
                    if convIDCache.count < 4_096 {
                        convIDCache[convID] = encoded
                    }
                    convBytes = encoded
                    lastConvID = convID
                    lastConvBytes = encoded
                    hasLastConv = true
                }

                let rawModelID = recPtr.pointee.rawModelID
                let displayModelID = recPtr.pointee.displayModelID
                let displayName = recPtr.pointee.displayName
                let canonicalFamilyID = recPtr.pointee.canonicalFamilyID

                let modelBytes: [UInt8]
                if lastModelIndex >= 0
                    && modelEntries[lastModelIndex].rawModelID == rawModelID
                    && modelEntries[lastModelIndex].displayModelID == displayModelID
                    && modelEntries[lastModelIndex].displayName == displayName
                    && modelEntries[lastModelIndex].canonicalFamilyID == canonicalFamilyID {
                    modelBytes = modelEntries[lastModelIndex].bytes
                } else {
                    var foundIdx = -1
                    var mIdx = 0
                    while mIdx < modelEntries.count {
                        let e = modelEntries[mIdx]
                        if e.rawModelID == rawModelID
                            && e.displayModelID == displayModelID
                            && e.displayName == displayName
                            && e.canonicalFamilyID == canonicalFamilyID {
                            foundIdx = mIdx
                            break
                        }
                        mIdx += 1
                    }
                    if foundIdx >= 0 {
                        lastModelIndex = foundIdx
                        modelBytes = modelEntries[foundIdx].bytes
                    } else {
                        let effectiveDisplayID = recPtr.pointee.effectiveDisplayModelID
                        let effortRaw = ModelIDNormalizer.extractEffortTier(
                            rawModelID: rawModelID,
                            displayLabel: displayModelID ?? displayName
                        ).rawValue
                        let colBuf = FastByteBuffer(initialCapacity: 128)
                        appendCSVField(canonicalFamilyID, neutralizeFormula: true, to: colBuf)
                        colBuf.appendByte(commaByte)
                        appendCSVField(displayName, neutralizeFormula: true, to: colBuf)
                        colBuf.appendByte(commaByte)
                        appendCSVField(effectiveDisplayID, neutralizeFormula: true, to: colBuf)
                        colBuf.appendByte(commaByte)
                        appendCSVField(rawModelID, neutralizeFormula: true, to: colBuf)
                        colBuf.appendByte(commaByte)
                        colBuf.appendASCII(effortRaw)
                        let slice = colBuf.copyBytes()
                        lastModelIndex = modelEntries.count
                        modelEntries.append(
                            ModelColsEntry(
                                rawModelID: rawModelID,
                                displayName: displayName,
                                displayModelID: displayModelID,
                                canonicalFamilyID: canonicalFamilyID,
                                bytes: slice
                            )
                        )
                        modelBytes = slice
                    }
                }

                let responseID = recPtr.pointee.responseID
                let respExtra = responseID.map { $0.utf8.count * 2 + 4 } ?? 0
                // Reserve once per row so all fixed/numeric fields write directly into raw memory.
                buf.ensureCapacity(convBytes.count + modelBytes.count + respExtra + 640)
                let out = buf.base
                var pos = buf.count

                writeArray(convBytes, to: out, pos: &pos)
                out[pos] = commaByte; pos += 1
                writeInt64(Int64(recPtr.pointee.turnKey.stepIndex), to: out, pos: &pos)
                out[pos] = commaByte; pos += 1
                if let ts = recPtr.pointee.timestamp {
                    writeISO8601UTC(ts, dayCache: &dayCache, to: out, pos: &pos)
                }
                out[pos] = commaByte; pos += 1
                writeArray(modelBytes, to: out, pos: &pos)
                out[pos] = commaByte; pos += 1

                switch recPtr.pointee.clientSurface ?? .unknown {
                case .antigravity: writeArray(bytesAntigravity, to: out, pos: &pos)
                case .antigravityCLI: writeArray(bytesAntigravityCLI, to: out, pos: &pos)
                case .antigravityIDE: writeArray(bytesAntigravityIDE, to: out, pos: &pos)
                case .antigravityACP: writeArray(bytesAntigravityACP, to: out, pos: &pos)
                case .unknown: writeArray(bytesUnknownSurface, to: out, pos: &pos)
                }
                out[pos] = commaByte; pos += 1

                writeInt64(recPtr.pointee.inputTokens, to: out, pos: &pos)
                out[pos] = commaByte; pos += 1
                writeInt64(recPtr.pointee.outputTokens, to: out, pos: &pos)
                out[pos] = commaByte; pos += 1
                if let thinking = recPtr.pointee.thinkingTokens {
                    writeInt64(thinking, to: out, pos: &pos)
                }
                out[pos] = commaByte; pos += 1
                writeInt64(recPtr.pointee.cacheReadTokens, to: out, pos: &pos)
                out[pos] = commaByte; pos += 1
                writeInt64(recPtr.pointee.cacheWrite5mTokens, to: out, pos: &pos)
                out[pos] = commaByte; pos += 1
                writeInt64(recPtr.pointee.cacheWrite1hTokens, to: out, pos: &pos)
                out[pos] = commaByte; pos += 1
                writeInt64(recPtr.pointee.totalPromptTokens, to: out, pos: &pos)
                out[pos] = commaByte; pos += 1
                writeInt64(recPtr.pointee.totalTokens, to: out, pos: &pos)
                out[pos] = commaByte; pos += 1
                if let hitRate = recPtr.pointee.cacheHitRate {
                    writeRate(hitRate, to: out, pos: &pos)
                }
                out[pos] = commaByte; pos += 1
                writeArray(recPtr.pointee.costBreakdown.usedAboveThresholdRates ? bytesTrue : bytesFalse, to: out, pos: &pos)
                out[pos] = commaByte; pos += 1
                writeArray(recPtr.pointee.isPriced ? bytesTrue : bytesFalse, to: out, pos: &pos)
                out[pos] = commaByte; pos += 1

                if let v = recPtr.pointee.costBreakdown.totalUSD { writeExactDecimal(v, to: out, pos: &pos) }
                out[pos] = commaByte; pos += 1
                if let v = recPtr.pointee.costBreakdown.inputUSD { writeExactDecimal(v, to: out, pos: &pos) }
                out[pos] = commaByte; pos += 1
                if let v = recPtr.pointee.costBreakdown.outputUSD { writeExactDecimal(v, to: out, pos: &pos) }
                out[pos] = commaByte; pos += 1
                if let v = recPtr.pointee.costBreakdown.cacheReadUSD { writeExactDecimal(v, to: out, pos: &pos) }
                out[pos] = commaByte; pos += 1
                if let v = recPtr.pointee.costBreakdown.cacheWrite5mUSD { writeExactDecimal(v, to: out, pos: &pos) }
                out[pos] = commaByte; pos += 1
                if let v = recPtr.pointee.costBreakdown.cacheWrite1hUSD { writeExactDecimal(v, to: out, pos: &pos) }
                out[pos] = commaByte; pos += 1

                if let v = recPtr.pointee.ttftMs { writeInt64(v, to: out, pos: &pos) }
                out[pos] = commaByte; pos += 1
                if let v = recPtr.pointee.streamingMs { writeInt64(v, to: out, pos: &pos) }
                out[pos] = commaByte; pos += 1
                if let v = recPtr.pointee.totalDurationMs { writeInt64(v, to: out, pos: &pos) }
                out[pos] = commaByte; pos += 1
                if let v = recPtr.pointee.decodeTokensPerSecond { writeRate(v, to: out, pos: &pos) }
                out[pos] = commaByte; pos += 1
                if let v = recPtr.pointee.e2eTokensPerSecond { writeRate(v, to: out, pos: &pos) }
                out[pos] = commaByte; pos += 1
                switch recPtr.pointee.speedMeasurementKind {
                case .exactDecode: writeArray(bytesSpeedExactDecode, to: out, pos: &pos)
                case .bufferedE2E: writeArray(bytesSpeedBufferedE2E, to: out, pos: &pos)
                case .unmeasured: writeArray(bytesSpeedUnmeasured, to: out, pos: &pos)
                }
                out[pos] = commaByte; pos += 1
                if let reason = recPtr.pointee.speedExclusionReason {
                    switch reason {
                    case .noNativeTiming: writeArray(bytesExclNoNativeTiming, to: out, pos: &pos)
                    case .missingTimingComponent: writeArray(bytesExclMissingTimingComponent, to: out, pos: &pos)
                    case .tooFewOutputTokens: writeArray(bytesExclTooFewOutputTokens, to: out, pos: &pos)
                    case .tooShortStreamingDuration: writeArray(bytesExclTooShortStreamingDuration, to: out, pos: &pos)
                    case .implausibleBurstSpike: writeArray(bytesExclImplausibleBurstSpike, to: out, pos: &pos)
                    case .stalledDuration: writeArray(bytesExclStalledDuration, to: out, pos: &pos)
                    case .sharedGenerationTiming: writeArray(bytesExclSharedGenerationTiming, to: out, pos: &pos)
                    }
                }
                out[pos] = commaByte; pos += 1

                switch recPtr.pointee.source {
                case .sqliteProtobuf: writeArray(bytesSqliteSource, to: out, pos: &pos)
                case .transcriptJSONL: writeArray(bytesJsonlSource, to: out, pos: &pos)
                }
                out[pos] = commaByte; pos += 1

                buf.count = pos
                if let respID = responseID, !respID.isEmpty {
                    appendCSVField(respID, neutralizeFormula: true, to: buf)
                    pos = buf.count
                }
                buf.ensureCapacity(2)
                buf.base[pos] = crByte
                buf.base[pos + 1] = lfByte
                buf.count = pos + 2
            }
        }

        return UsageExportDocument(
            suggestedFilename: makeSuggestedFilename(snapshot: snapshot, scope: .requests, format: .csv),
            mimeType: UsageExportFormat.csv.mimeType,
            data: buf.toData(),
            rowCount: requests.count
        )
    }

    /// Exports root session trees (including subagent amplification & workspace attribution) as RFC 4180 CSV.
    public static func exportSessionsCSV(snapshot: UsageAggregateSnapshot) -> UsageExportDocument {
        let buf = FastByteBuffer(initialCapacity: snapshot.sessionTrees.count * 260 + 512)
        var dayCache = ISO8601DayCache()

        let header = "root_conversation_id,title,workspace_name,workspace_path,client_surface,started_at_utc,last_activity_at_utc,active_duration_seconds,request_count,root_request_count,subagent_count,subagent_request_count,total_tokens,total_prompt_tokens,total_output_tokens,total_thinking_tokens,cache_hit_rate,total_cost_usd,root_cost_usd,subagent_cost_usd,subagent_cost_share,subagent_amplification_ratio,long_context_request_count,first_long_context_step,max_prompt_tokens,primary_model,models_used\r\n"
        buf.appendASCII(header)

        for tree in snapshot.sessionTrees {
            appendCSVField(tree.rootConversationID, neutralizeFormula: true, to: buf)
            buf.appendByte(commaByte)
            appendCSVField(tree.title, neutralizeFormula: true, to: buf)
            buf.appendByte(commaByte)
            appendCSVField(tree.workspaceName, neutralizeFormula: true, to: buf)
            buf.appendByte(commaByte)
            if let path = tree.workspacePath, !path.isEmpty {
                appendCSVField(path, neutralizeFormula: true, to: buf)
            }
            buf.appendByte(commaByte)
            buf.appendASCII(tree.clientSurface.rawValue)
            buf.appendByte(commaByte)
            buf.ensureCapacity(512)
            let out = buf.base
            var pos = buf.count
            if let ts = tree.startedAt { writeISO8601UTC(ts, dayCache: &dayCache, to: out, pos: &pos) }
            out[pos] = commaByte; pos += 1
            if let ts = tree.lastActivityAt { writeISO8601UTC(ts, dayCache: &dayCache, to: out, pos: &pos) }
            out[pos] = commaByte; pos += 1
            writeRate(tree.activeDurationSeconds, to: out, pos: &pos)
            out[pos] = commaByte; pos += 1
            writeInt64(Int64(tree.requestCount), to: out, pos: &pos)
            out[pos] = commaByte; pos += 1
            writeInt64(Int64(tree.rootRequestCount), to: out, pos: &pos)
            out[pos] = commaByte; pos += 1
            writeInt64(Int64(tree.subagentCount), to: out, pos: &pos)
            out[pos] = commaByte; pos += 1
            writeInt64(Int64(tree.subagentRequestCount), to: out, pos: &pos)
            out[pos] = commaByte; pos += 1
            writeInt64(tree.totalTokens, to: out, pos: &pos)
            out[pos] = commaByte; pos += 1
            writeInt64(tree.totalPromptTokens, to: out, pos: &pos)
            out[pos] = commaByte; pos += 1
            writeInt64(tree.totalOutputTokens, to: out, pos: &pos)
            out[pos] = commaByte; pos += 1
            writeInt64(tree.totalThinkingTokens, to: out, pos: &pos)
            out[pos] = commaByte; pos += 1
            if let hit = tree.cacheHitRate { writeRate(hit, to: out, pos: &pos) }
            out[pos] = commaByte; pos += 1
            writeExactDecimal(tree.totalCostUSD, to: out, pos: &pos)
            out[pos] = commaByte; pos += 1
            writeExactDecimal(tree.rootCostUSD, to: out, pos: &pos)
            out[pos] = commaByte; pos += 1
            writeExactDecimal(tree.subagentCostUSD, to: out, pos: &pos)
            out[pos] = commaByte; pos += 1
            writeRate(tree.subagentCostShare, to: out, pos: &pos)
            out[pos] = commaByte; pos += 1
            if let amp = tree.subagentAmplificationRatio { writeRate(amp, to: out, pos: &pos) }
            out[pos] = commaByte; pos += 1
            writeInt64(Int64(tree.longContextRequestCount), to: out, pos: &pos)
            out[pos] = commaByte; pos += 1
            if let step = tree.firstLongContextStepIndex { writeInt64(Int64(step), to: out, pos: &pos) }
            out[pos] = commaByte; pos += 1
            writeInt64(tree.maxPromptTokens, to: out, pos: &pos)
            out[pos] = commaByte; pos += 1
            buf.count = pos

            appendCSVField(tree.primaryModelName, neutralizeFormula: true, to: buf)
            buf.appendByte(commaByte)
            appendCSVField(tree.modelsUsed.joined(separator: "; "), neutralizeFormula: true, to: buf)
            buf.appendCRLF()
        }

        return UsageExportDocument(
            suggestedFilename: makeSuggestedFilename(snapshot: snapshot, scope: .sessions, format: .csv),
            mimeType: UsageExportFormat.csv.mimeType,
            data: buf.toData(),
            rowCount: snapshot.sessionTrees.count
        )
    }

    /// Exports high-level FinOps + attribution summary metrics as RFC 4180 CSV.
    public static func exportSummaryCSV(snapshot: UsageAggregateSnapshot) -> UsageExportDocument {
        let estimatedRows = 1 + snapshot.workspaces.count + snapshot.effortTiers.count + snapshot.clientSurfaces.count
        let buf = FastByteBuffer(initialCapacity: estimatedRows * 96 + 128)

        buf.appendASCII("section,key,requests,total_tokens,estimated_cost_usd,cache_net_savings_usd,cost_share\r\n")

        @inline(__always)
        func writeSummaryRowTail(
            requests: Int,
            totalTokens: Int64,
            costUSD: Decimal,
            cacheNetSavingsUSD: Decimal,
            costShare: Double
        ) {
            buf.ensureCapacity(160)
            let out = buf.base
            var pos = buf.count
            out[pos] = commaByte; pos += 1
            writeInt64(Int64(requests), to: out, pos: &pos)
            out[pos] = commaByte; pos += 1
            writeInt64(totalTokens, to: out, pos: &pos)
            out[pos] = commaByte; pos += 1
            writeExactDecimal(costUSD, to: out, pos: &pos)
            out[pos] = commaByte; pos += 1
            writeExactDecimal(cacheNetSavingsUSD, to: out, pos: &pos)
            out[pos] = commaByte; pos += 1
            writeRate(costShare, to: out, pos: &pos)
            out[pos] = crByte; pos += 1
            out[pos] = lfByte; pos += 1
            buf.count = pos
        }

        buf.appendASCII("overall,")
        buf.appendASCII(timeRangeSlug(snapshot.timeRange))
        writeSummaryRowTail(
            requests: snapshot.totalRequests,
            totalTokens: snapshot.totalTokens,
            costUSD: snapshot.totalCostUSD,
            cacheNetSavingsUSD: snapshot.finOps.cacheNetSavingsUSD,
            costShare: 1.0
        )

        for ws in snapshot.workspaces {
            buf.appendASCII("workspace,")
            appendCSVField(ws.displayName, neutralizeFormula: true, to: buf)
            writeSummaryRowTail(
                requests: ws.requestCount,
                totalTokens: ws.totalTokens,
                costUSD: ws.totalCostUSD,
                cacheNetSavingsUSD: ws.cacheNetSavingsUSD,
                costShare: ws.costShare
            )
        }
        for effort in snapshot.effortTiers {
            buf.appendASCII("effort_tier,")
            buf.appendASCII(effort.tier.rawValue)
            writeSummaryRowTail(
                requests: effort.requestCount,
                totalTokens: effort.totalTokens,
                costUSD: effort.estimatedCostUSD,
                cacheNetSavingsUSD: effort.cacheNetSavingsUSD,
                costShare: effort.costShare
            )
        }
        for surface in snapshot.clientSurfaces {
            buf.appendASCII("client_surface,")
            buf.appendASCII(surface.surface.rawValue)
            writeSummaryRowTail(
                requests: surface.requestCount,
                totalTokens: surface.totalTokens,
                costUSD: surface.estimatedCostUSD,
                cacheNetSavingsUSD: surface.cacheNetSavingsUSD,
                costShare: surface.costShare
            )
        }

        return UsageExportDocument(
            suggestedFilename: makeSuggestedFilename(snapshot: snapshot, scope: .summary, format: .csv),
            mimeType: UsageExportFormat.csv.mimeType,
            data: buf.toData(),
            rowCount: estimatedRows
        )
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

        let data: Data
        let rowCount: Int
        switch scope {
        case .summary:
            let sessionOverviews = snapshot.sessionTrees.map(SessionOverviewJSON.init(from:))
            let payload = SummaryJSONPayload(
                schemaVersion: exportSchemaVersion,
                scope: .summary,
                generatedAt: snapshot.generatedAt,
                timeRange: snapshot.timeRange,
                metadataAvailability: snapshot.metadataAvailability,
                pricingCoverage: snapshot.pricingCoverage,
                totalRequests: snapshot.totalRequests,
                pricedRequests: snapshot.pricedRequests,
                unpricedRequests: snapshot.unpricedRequests,
                totalTokens: snapshot.totalTokens,
                totalInputTokens: snapshot.totalInputTokens,
                totalOutputTokens: snapshot.totalOutputTokens,
                totalThinkingTokens: snapshot.totalThinkingTokens,
                totalCacheReadTokens: snapshot.totalCacheReadTokens,
                totalCacheWriteTokens: snapshot.totalCacheWriteTokens,
                totalCostUSD: formatExactDecimal(snapshot.totalCostUSD),
                overallCacheHitRate: snapshot.overallCacheHitRate,
                weightedDecodeTokensPerSecond: snapshot.weightedDecodeTokensPerSecond,
                weightedE2ETokensPerSecond: snapshot.weightedE2ETokensPerSecond,
                medianTTFTMs: snapshot.medianTTFTMs,
                finOps: snapshot.finOps,
                rolling5hBurnRate: snapshot.rolling5hBurnRate,
                models: snapshot.models,
                workspaces: snapshot.workspaces,
                effortTiers: snapshot.effortTiers,
                clientSurfaces: snapshot.clientSurfaces,
                sessionTrees: sessionOverviews,
                dailyBuckets: snapshot.dailyBuckets,
                activityMatrix: snapshot.activityMatrix,
                calendarHeatmap: snapshot.calendarHeatmap
            )
            data = try encoder.encode(payload)
            rowCount = snapshot.sessionTrees.count + snapshot.models.count + snapshot.workspaces.count
        case .requests:
            let payload = RequestsJSONPayload(
                schemaVersion: exportSchemaVersion,
                scope: .requests,
                generatedAt: snapshot.generatedAt,
                timeRange: snapshot.timeRange,
                totalRequests: snapshot.requests.count,
                requests: snapshot.requests
            )
            data = try encoder.encode(payload)
            rowCount = snapshot.requests.count
        case .sessions:
            let payload = SessionsJSONPayload(
                schemaVersion: exportSchemaVersion,
                scope: .sessions,
                generatedAt: snapshot.generatedAt,
                timeRange: snapshot.timeRange,
                metadataAvailability: snapshot.metadataAvailability,
                totalSessions: snapshot.sessionTrees.count,
                sessionTrees: snapshot.sessionTrees
            )
            data = try encoder.encode(payload)
            rowCount = snapshot.sessionTrees.count
        }

        return UsageExportDocument(
            suggestedFilename: makeSuggestedFilename(snapshot: snapshot, scope: scope, format: .json),
            mimeType: UsageExportFormat.json.mimeType,
            data: data,
            rowCount: rowCount
        )
    }

    // MARK: - RFC 4180 CSV & Formatting Primitives

    /// Neutralizes spreadsheet formula injection on untrusted text fields starting with `=`, `+`, `-`, `@`, `\t`, or `\r`
    /// (including whitespace-prefixed formulas).
    public static func sanitizeCSVText(_ value: String) -> String {
        var copy = value
        let needsPrefix = copy.withUTF8 { needsFormulaNeutralization($0) }
        return needsPrefix ? ("'" + value) : value
    }

    /// Encodes a single RFC 4180 CSV field, applying formula neutralization when `neutralizeFormula == true`.
    public static func encodeCSVField(_ raw: String, neutralizeFormula: Bool) -> String {
        String(decoding: encodeCSVFieldBytes(raw, neutralizeFormula: neutralizeFormula), as: UTF8.self)
    }

    /// Exact POSIX base-10 string representation of a `Decimal` (zero `Double` rounding drift, locale-independent).
    public static func formatExactDecimal(_ value: Decimal) -> String {
        let buf = FastByteBuffer(initialCapacity: 64)
        var pos = 0
        writeExactDecimal(value, to: buf.base, pos: &pos)
        buf.count = pos
        return String(decoding: buf.copyBytes(), as: UTF8.self)
    }

    /// Pure-Swift UTC ISO-8601 formatter (`YYYY-MM-DDTHH:MM:SSZ`) with zero ICU allocation.
    public static func formatISO8601UTC(_ date: Date) -> String {
        let buf = FastByteBuffer(initialCapacity: 24)
        var dayCache = ISO8601DayCache()
        var pos = 0
        writeISO8601UTC(date, dayCache: &dayCache, to: buf.base, pos: &pos)
        buf.count = pos
        return String(decoding: buf.copyBytes(), as: UTF8.self)
    }

    // MARK: - Fast Raw Byte Buffer & Zero-Call-Overhead Pointer Writers

    private struct ISO8601DayCache {
        var valid: Bool = false
        var unixDays: Int64 = 0
        var y0: UInt8 = 0
        var y1: UInt8 = 0
        var y2: UInt8 = 0
        var y3: UInt8 = 0
        var m0: UInt8 = 0
        var m1: UInt8 = 0
        var d0: UInt8 = 0
        var d1: UInt8 = 0
    }

    private final class FastByteBuffer {
        var base: UnsafeMutablePointer<UInt8>
        var count: Int = 0
        var capacity: Int

        init(initialCapacity: Int) {
            let cap = max(64, initialCapacity)
            self.capacity = cap
            self.base = UnsafeMutablePointer<UInt8>.allocate(capacity: cap)
        }

        deinit {
            base.deallocate()
        }

        @inline(__always)
        func ensureCapacity(_ additional: Int) {
            let needed = count + additional
            if needed <= capacity { return }
            grow(toAtLeast: needed)
        }

        private func grow(toAtLeast needed: Int) {
            var newCap = capacity * 2
            while newCap < needed {
                newCap *= 2
            }
            let newBase = UnsafeMutablePointer<UInt8>.allocate(capacity: newCap)
            if count > 0 {
                newBase.initialize(from: base, count: count)
            }
            base.deallocate()
            base = newBase
            capacity = newCap
        }

        @inline(__always)
        func appendByte(_ byte: UInt8) {
            ensureCapacity(1)
            base[count] = byte
            count += 1
        }

        @inline(__always)
        func appendCRLF() {
            ensureCapacity(2)
            base[count] = UsageExporter.crByte
            base[count + 1] = UsageExporter.lfByte
            count += 2
        }

        @inline(__always)
        func appendASCII(_ string: String) {
            var copy = string
            copy.withUTF8 { src in
                let n = src.count
                guard n > 0, let srcBase = src.baseAddress else { return }
                ensureCapacity(n)
                (base + count).initialize(from: srcBase, count: n)
                count += n
            }
        }

        func copyBytes() -> [UInt8] {
            guard count > 0 else { return [] }
            return Array(UnsafeBufferPointer(start: base, count: count))
        }

        func toData() -> Data {
            Data(bytes: base, count: count)
        }
    }

    @inline(__always)
    private static func writeArray(
        _ array: [UInt8],
        to out: UnsafeMutablePointer<UInt8>,
        pos: inout Int
    ) {
        let n = array.count
        guard n > 0 else { return }
        array.withUnsafeBufferPointer { src in
            if let srcBase = src.baseAddress {
                (out + pos).initialize(from: srcBase, count: n)
            }
        }
        pos += n
    }

    @inline(__always)
    private static func needsFormulaNeutralization(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        guard bytes.count > 0 else { return false }
        let first = bytes[0]
        if first == 0x3D || first == 0x2B || first == 0x2D || first == 0x40 || first == 0x09 || first == 0x0D {
            return true
        }
        var i = 0
        while i < bytes.count {
            let b = bytes[i]
            if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0B || b == 0x0C || b == 0x0D {
                i += 1
                continue
            }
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
    private static func appendCSVField(
        _ raw: String,
        neutralizeFormula: Bool,
        to buf: FastByteBuffer
    ) {
        var copy = raw
        copy.withUTF8 { src in
            let n = src.count
            guard n > 0 else { return }
            let addPrefix = neutralizeFormula && needsFormulaNeutralization(src)
            var needsQuotes = false
            var i = 0
            while i < n {
                let b = src[i]
                if b == commaByte || b == quoteByte || b == lfByte || b == crByte {
                    needsQuotes = true
                    break
                }
                i += 1
            }
            if !needsQuotes {
                buf.ensureCapacity(n + (addPrefix ? 1 : 0))
                if addPrefix {
                    buf.base[buf.count] = apostropheByte
                    buf.count += 1
                }
                if let srcBase = src.baseAddress {
                    (buf.base + buf.count).initialize(from: srcBase, count: n)
                    buf.count += n
                }
                return
            }
            buf.ensureCapacity(n * 2 + 3)
            let out = buf.base
            var pos = buf.count
            out[pos] = quoteByte; pos += 1
            if addPrefix {
                out[pos] = apostropheByte; pos += 1
            }
            var j = 0
            while j < n {
                let b = src[j]
                if b == quoteByte {
                    out[pos] = quoteByte
                    out[pos + 1] = quoteByte
                    pos += 2
                } else {
                    out[pos] = b
                    pos += 1
                }
                j += 1
            }
            out[pos] = quoteByte; pos += 1
            buf.count = pos
        }
    }

    /// Zero-Foundation, zero-closure exact base-10 `Decimal` serializer writing directly into `out[pos...]`.
    /// Caller guarantees at least 56 bytes of free capacity at `out + pos`.
    @inline(__always)
    private static func writeExactDecimal(
        _ value: Decimal,
        to out: UnsafeMutablePointer<UInt8>,
        pos: inout Int
    ) {
        // In Foundation.Decimal, `_length == 0` covers both zero and NaN in a single integer load.
        let length = Int(value._length)
        if length == 0 {
            out[pos] = zeroByte
            pos += 1
            return
        }
        let exp = Int(value._exponent)
        guard length <= 4, exp >= -24, exp <= 18 else {
            var copy = value
            var fallback = NSDecimalString(&copy, nil)
            fallback.withUTF8 { src in
                let n = src.count
                if n > 0, let srcBase = src.baseAddress {
                    (out + pos).initialize(from: srcBase, count: n)
                    pos += n
                }
            }
            return
        }

        let m = value._mantissa
        var mantissa: UInt64 = UInt64(m.0)
        if length >= 2 { mantissa |= UInt64(m.1) << 16 }
        if length >= 3 { mantissa |= UInt64(m.2) << 32 }
        if length >= 4 { mantissa |= UInt64(m.3) << 48 }
        if mantissa == 0 {
            out[pos] = zeroByte
            pos += 1
            return
        }

        if value._isNegative != 0 {
            out[pos] = minusByte
            pos += 1
        }

        if exp >= 0 {
            let startPos = pos
            var n = mantissa
            while n > 0 {
                out[pos] = zeroByte &+ UInt8(n % 10)
                pos += 1
                n /= 10
            }
            var lo = startPos
            var hi = pos - 1
            while lo < hi {
                let tmp = out[lo]
                out[lo] = out[hi]
                out[hi] = tmp
                lo += 1
                hi -= 1
            }
            var z = 0
            while z < exp {
                out[pos] = zeroByte
                pos += 1
                z += 1
            }
            return
        }

        // Negative exponent: strip trailing fractional zeros directly via integer division before emitting!
        var fracDigits = -exp
        var n = mantissa
        while fracDigits > 0 && (n % 10) == 0 {
            n /= 10
            fracDigits -= 1
        }
        if fracDigits == 0 {
            let startPos = pos
            while n > 0 {
                out[pos] = zeroByte &+ UInt8(n % 10)
                pos += 1
                n /= 10
            }
            var lo = startPos
            var hi = pos - 1
            while lo < hi {
                let tmp = out[lo]
                out[lo] = out[hi]
                out[hi] = tmp
                lo += 1
                hi -= 1
            }
            return
        }

        // Emit reversed digits directly into `out[pos...]`, then insert '.' / leading '0.' in-place!
        let digitStart = pos
        while n > 0 {
            out[pos] = zeroByte &+ UInt8(n % 10)
            pos += 1
            n /= 10
        }
        let digitCount = pos - digitStart
        if digitCount <= fracDigits {
            let leadingZeros = fracDigits - digitCount
            let shift = 2 + leadingZeros
            // Copy digits forward in forward order from the end to avoid clobbering
            var dst = digitStart + shift
            var src = digitStart + digitCount - 1
            // Write reversed digits in forward order into temporary end range if overlapping?
            // Notice: out[digitStart ..< digitStart+digitCount] holds reversed digits;
            // final layout is: "0." + leadingZeros*'0' + forwardDigits[0..<digitCount].
            // Reverse in place first, then memmove right by `shift`!
            var lo = digitStart
            var hi = digitStart + digitCount - 1
            while lo < hi {
                let tmp = out[lo]
                out[lo] = out[hi]
                out[hi] = tmp
                lo += 1
                hi -= 1
            }
            src = digitStart + digitCount - 1
            dst = digitStart + shift + digitCount - 1
            while src >= digitStart {
                out[dst] = out[src]
                src -= 1
                dst -= 1
            }
            out[digitStart] = zeroByte
            out[digitStart + 1] = dotByte
            var z = 0
            while z < leadingZeros {
                out[digitStart + 2 + z] = zeroByte
                z += 1
            }
            pos = digitStart + shift + digitCount
        } else {
            // Whole part + '.' + fractional part: reverse all digits in-place, then shift fractional right by 1 for '.'
            var lo = digitStart
            var hi = digitStart + digitCount - 1
            while lo < hi {
                let tmp = out[lo]
                out[lo] = out[hi]
                out[hi] = tmp
                lo += 1
                hi -= 1
            }
            let dotPos = digitStart + (digitCount - fracDigits)
            var idx = digitStart + digitCount - 1
            while idx >= dotPos {
                out[idx + 1] = out[idx]
                idx -= 1
            }
            out[dotPos] = dotByte
            pos = digitStart + digitCount + 1
        }
    }

    @inline(__always)
    private static func writeInt64(
        _ value: Int64,
        to out: UnsafeMutablePointer<UInt8>,
        pos: inout Int
    ) {
        if value == 0 {
            out[pos] = zeroByte
            pos += 1
            return
        }
        let magnitude: UInt64
        if value < 0 {
            out[pos] = minusByte
            pos += 1
            magnitude = value.magnitude
        } else {
            magnitude = UInt64(value)
        }
        let startPos = pos
        var n = magnitude
        while n > 0 {
            out[pos] = zeroByte &+ UInt8(n % 10)
            pos += 1
            n /= 10
        }
        var lo = startPos
        var hi = pos - 1
        while lo < hi {
            let tmp = out[lo]
            out[lo] = out[hi]
            out[hi] = tmp
            lo += 1
            hi -= 1
        }
    }

    @inline(__always)
    private static func writeISO8601UTC(
        _ date: Date,
        dayCache: inout ISO8601DayCache,
        to out: UnsafeMutablePointer<UInt8>,
        pos: inout Int
    ) {
        let t = date.timeIntervalSince1970
        guard t.isFinite else { return }
        let clamped = min(max(t, -62_135_596_800.0), 253_402_300_799.0)
        let secs = Int64(floor(clamped))
        let days = UsageAggregator.floorDiv(secs, 86_400)
        var rem = secs - days * 86_400
        if rem < 0 { rem += 86_400 }
        let hour = Int(rem / 3_600)
        let minute = Int((rem % 3_600) / 60)
        let second = Int(rem % 60)

        if !dayCache.valid || dayCache.unixDays != days {
            let (year, month, day) = UsageAggregator.civilDateFromUnixDays(days)
            let y = min(max(year, 0), 9_999)
            dayCache.valid = true
            dayCache.unixDays = days
            dayCache.y0 = zeroByte &+ UInt8(y / 1_000)
            dayCache.y1 = zeroByte &+ UInt8((y / 100) % 10)
            dayCache.y2 = zeroByte &+ UInt8((y / 10) % 10)
            dayCache.y3 = zeroByte &+ UInt8(y % 10)
            dayCache.m0 = zeroByte &+ UInt8(month / 10)
            dayCache.m1 = zeroByte &+ UInt8(month % 10)
            dayCache.d0 = zeroByte &+ UInt8(day / 10)
            dayCache.d1 = zeroByte &+ UInt8(day % 10)
        }

        let p = pos
        out[p + 0] = dayCache.y0
        out[p + 1] = dayCache.y1
        out[p + 2] = dayCache.y2
        out[p + 3] = dayCache.y3
        out[p + 4] = minusByte
        out[p + 5] = dayCache.m0
        out[p + 6] = dayCache.m1
        out[p + 7] = minusByte
        out[p + 8] = dayCache.d0
        out[p + 9] = dayCache.d1
        out[p + 10] = 0x54 // 'T'
        out[p + 11] = zeroByte &+ UInt8(hour / 10)
        out[p + 12] = zeroByte &+ UInt8(hour % 10)
        out[p + 13] = 0x3A // ':'
        out[p + 14] = zeroByte &+ UInt8(minute / 10)
        out[p + 15] = zeroByte &+ UInt8(minute % 10)
        out[p + 16] = 0x3A // ':'
        out[p + 17] = zeroByte &+ UInt8(second / 10)
        out[p + 18] = zeroByte &+ UInt8(second % 10)
        out[p + 19] = 0x5A // 'Z'
        pos = p + 20
    }

    @inline(__always)
    private static func writeRate(
        _ value: Double,
        to out: UnsafeMutablePointer<UInt8>,
        pos: inout Int
    ) {
        guard value.isFinite else { return }
        let scaledDouble = (value * 10_000.0).rounded()
        guard abs(scaledDouble) < Double(Int64.max / 2) else { return }
        let scaled = Int64(scaledDouble)
        if scaled < 0 {
            out[pos] = minusByte
            pos += 1
        }
        let absVal = scaled < 0 ? -scaled : scaled
        let whole = absVal / 10_000
        let frac = Int(absVal % 10_000)
        writeInt64(whole, to: out, pos: &pos)
        let p = pos
        out[p + 0] = dotByte
        out[p + 1] = zeroByte &+ UInt8(frac / 1_000)
        out[p + 2] = zeroByte &+ UInt8((frac / 100) % 10)
        out[p + 3] = zeroByte &+ UInt8((frac / 10) % 10)
        out[p + 4] = zeroByte &+ UInt8(frac % 10)
        pos = p + 5
    }

    private static func timeRangeSlug(_ range: UsageTimeRange) -> String {
        switch range {
        case .day24h: return "24h"
        case .days7: return "7d"
        case .days30: return "30d"
        case .all: return "all"
        }
    }

    private static func makeSuggestedFilename(
        snapshot: UsageAggregateSnapshot,
        scope: UsageExportScope,
        format: UsageExportFormat
    ) -> String {
        let t = snapshot.generatedAt.timeIntervalSince1970
        let clamped = t.isFinite ? min(max(t, -62_135_596_800.0), 253_402_300_799.0) : 0
        let secs = Int64(floor(clamped))
        let days = UsageAggregator.floorDiv(secs, 86_400)
        let (year, month, day) = UsageAggregator.civilDateFromUnixDays(days)
        let buf = FastByteBuffer(initialCapacity: 8)
        let out = buf.base
        let y = min(max(year, 0), 9_999)
        out[0] = zeroByte &+ UInt8(y / 1_000)
        out[1] = zeroByte &+ UInt8((y / 100) % 10)
        out[2] = zeroByte &+ UInt8((y / 10) % 10)
        out[3] = zeroByte &+ UInt8(y % 10)
        out[4] = zeroByte &+ UInt8(month / 10)
        out[5] = zeroByte &+ UInt8(month % 10)
        out[6] = zeroByte &+ UInt8(day / 10)
        out[7] = zeroByte &+ UInt8(day % 10)
        buf.count = 8
        let datePart = String(decoding: buf.copyBytes(), as: UTF8.self)
        return "himalaya-usage-\(scope.rawValue)-\(timeRangeSlug(snapshot.timeRange))-\(datePart).\(format.fileExtension)"
    }

    /// Compact summary-level session tree representation (omitting per-step trajectories,
    /// which are exported in full under `UsageExportScope.sessions`).
    private struct SessionOverviewJSON: Encodable {
        let rootConversationID: String
        let title: String
        let workspaceName: String
        let workspacePath: String?
        let clientSurface: UsageClientSurface
        let startedAt: Date?
        let lastActivityAt: Date?
        let activeDurationSeconds: TimeInterval
        let requestCount: Int
        let rootRequestCount: Int
        let subagentCount: Int
        let subagentRequestCount: Int
        let totalTokens: Int64
        let totalPromptTokens: Int64
        let totalOutputTokens: Int64
        let totalThinkingTokens: Int64
        let cacheHitRate: Double?
        let totalCostUSD: Decimal
        let rootCostUSD: Decimal
        let subagentCostUSD: Decimal
        let subagentCostShare: Double
        let subagentAmplificationRatio: Double?
        let longContextRequestCount: Int
        let firstLongContextStepIndex: Int?
        let maxPromptTokens: Int64
        let primaryModelFamilyID: String
        let primaryModelName: String
        let modelsUsed: [String]
        let subagents: [UsageSubagentNode]
        let stepCount: Int

        init(from tree: UsageSessionTreeSummary) {
            self.rootConversationID = tree.rootConversationID
            self.title = tree.title
            self.workspaceName = tree.workspaceName
            self.workspacePath = tree.workspacePath
            self.clientSurface = tree.clientSurface
            self.startedAt = tree.startedAt
            self.lastActivityAt = tree.lastActivityAt
            self.activeDurationSeconds = tree.activeDurationSeconds
            self.requestCount = tree.requestCount
            self.rootRequestCount = tree.rootRequestCount
            self.subagentCount = tree.subagentCount
            self.subagentRequestCount = tree.subagentRequestCount
            self.totalTokens = tree.totalTokens
            self.totalPromptTokens = tree.totalPromptTokens
            self.totalOutputTokens = tree.totalOutputTokens
            self.totalThinkingTokens = tree.totalThinkingTokens
            self.cacheHitRate = tree.cacheHitRate
            self.totalCostUSD = tree.totalCostUSD
            self.rootCostUSD = tree.rootCostUSD
            self.subagentCostUSD = tree.subagentCostUSD
            self.subagentCostShare = tree.subagentCostShare
            self.subagentAmplificationRatio = tree.subagentAmplificationRatio
            self.longContextRequestCount = tree.longContextRequestCount
            self.firstLongContextStepIndex = tree.firstLongContextStepIndex
            self.maxPromptTokens = tree.maxPromptTokens
            self.primaryModelFamilyID = tree.primaryModelFamilyID
            self.primaryModelName = tree.primaryModelName
            self.modelsUsed = tree.modelsUsed
            self.subagents = tree.subagents
            self.stepCount = tree.stepTrajectory.count
        }
    }

    private struct SummaryJSONPayload: Encodable {
        let schemaVersion: Int
        let scope: UsageExportScope
        let generatedAt: Date
        let timeRange: UsageTimeRange
        let metadataAvailability: UsageMetadataAvailability
        let pricingCoverage: UsagePricingCoverageState
        let totalRequests: Int
        let pricedRequests: Int
        let unpricedRequests: Int
        let totalTokens: Int64
        let totalInputTokens: Int64
        let totalOutputTokens: Int64
        let totalThinkingTokens: Int64
        let totalCacheReadTokens: Int64
        let totalCacheWriteTokens: Int64
        let totalCostUSD: String
        let overallCacheHitRate: Double?
        let weightedDecodeTokensPerSecond: Double?
        let weightedE2ETokensPerSecond: Double?
        let medianTTFTMs: Double?
        let finOps: UsageFinOpsSummary
        let rolling5hBurnRate: UsageBurnRateState
        let models: [ModelUsageSummary]
        let workspaces: [UsageWorkspaceSummary]
        let effortTiers: [UsageEffortSummary]
        let clientSurfaces: [UsageClientSurfaceSummary]
        let sessionTrees: [SessionOverviewJSON]
        let dailyBuckets: [DailyUsageBucket]
        let activityMatrix: UsageActivityMatrixSnapshot
        let calendarHeatmap: UsageCalendarHeatmapSnapshot
    }

    private struct RequestsJSONPayload: Encodable {
        let schemaVersion: Int
        let scope: UsageExportScope
        let generatedAt: Date
        let timeRange: UsageTimeRange
        let totalRequests: Int
        let requests: [UsageRequestRecord]
    }

    private struct SessionsJSONPayload: Encodable {
        let schemaVersion: Int
        let scope: UsageExportScope
        let generatedAt: Date
        let timeRange: UsageTimeRange
        let metadataAvailability: UsageMetadataAvailability
        let totalSessions: Int
        let sessionTrees: [UsageSessionTreeSummary]
    }
}

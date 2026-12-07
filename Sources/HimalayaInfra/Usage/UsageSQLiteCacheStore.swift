internal import Foundation
internal import HimalayaCore
internal import Darwin
internal import os
internal import SQLite3

// MARK: - Cache Model Types

internal struct UsageDatabaseFingerprint: Codable, Equatable, Hashable, Sendable {
    let dbInode: UInt64, dbMtimeNs: Int64, dbSize: Int64, walMtimeNs: Int64?, walSize: Int64?
}
internal struct UsageTranscriptFingerprint: Codable, Equatable, Hashable, Sendable {
    let inode: UInt64, mtimeNs: Int64, size: Int64
}
internal struct UsageCachedDatabaseEntry: Equatable, Sendable {
    let fingerprint: UsageDatabaseFingerprint, turns: [RawUsageTurn]
    let maxStepIndex: Int?, completedStepCount: Int?, isForeign: Bool, cursorIdxSum: Int64?, cursorMetaBytesSum: Int64?
    init(fingerprint: UsageDatabaseFingerprint, turns: [RawUsageTurn], maxStepIndex: Int?, completedStepCount: Int?,
         isForeign: Bool, cursorIdxSum: Int64? = nil, cursorMetaBytesSum: Int64? = nil) {
        self.fingerprint = fingerprint; self.turns = turns; self.maxStepIndex = maxStepIndex; self.completedStepCount = completedStepCount
        self.isForeign = isForeign; self.cursorIdxSum = cursorIdxSum; self.cursorMetaBytesSum = cursorMetaBytesSum
    }
}
internal struct UsageCachedTranscriptEntry: Equatable, Sendable {
    let fingerprint: UsageTranscriptFingerprint, turns: [RawUsageTurn], parsedByteOffset: Int64
    let lastInheritedModel: String?, prunedByDBConversationID: String?
}
internal struct UsageCachedSummaryRow: Codable, Equatable, Sendable {
    let metadata: UsageConversationMetadata, scanRootSurface: UsageClientSurface, appDataDir: String?, lastModifiedTime: String?
}
internal struct UsageCachedSummaryDBEntry: Equatable, Sendable { let fingerprint: UsageDatabaseFingerprint, rows: [UsageCachedSummaryRow] }
internal struct UsageCacheSnapshot: Equatable, Sendable {
    let schemaVersion: Int
    var databases: [String: UsageCachedDatabaseEntry], transcripts: [String: UsageCachedTranscriptEntry], conversationSummaries: [String: UsageCachedSummaryDBEntry]
    static func empty(schemaVersion: Int) -> UsageCacheSnapshot {
        UsageCacheSnapshot(schemaVersion: schemaVersion, databases: [:], transcripts: [:], conversationSummaries: [:])
    }
}
internal struct UsageCacheDelta: Sendable {
    var upsertedDatabases: [String: UsageCachedDatabaseEntry] = [:], deletedDatabaseKeys: [String] = []
    var upsertedTranscripts: [String: UsageCachedTranscriptEntry] = [:], deletedTranscriptKeys: [String] = []
    var upsertedSummaries: [String: UsageCachedSummaryDBEntry] = [:], deletedSummaryKeys: [String] = []
    var isEmpty: Bool {
        upsertedDatabases.isEmpty && deletedDatabaseKeys.isEmpty && upsertedTranscripts.isEmpty
            && deletedTranscriptKeys.isEmpty && upsertedSummaries.isEmpty && deletedSummaryKeys.isEmpty
    }
}

// MARK: - Compact Binary POD + String-Table Codec

private enum UsageCacheBinaryCodec {
    private static let turnsMagic: UInt32 = 0x31545548     // "HUT1" LE
    private static let summariesMagic: UInt32 = 0x31535548 // "HUS1" LE
    private static let absentString = UInt32.max

    private struct Writer {
        var bytes: [UInt8] = []
        var stringTable: [String: UInt32] = [:]
        var strings: [String] = []

        mutating func intern(_ s: String) -> UInt32 {
            if let idx = stringTable[s] { return idx }
            let idx = UInt32(strings.count)
            stringTable[s] = idx; strings.append(s)
            return idx
        }
        mutating func internOpt(_ s: String?) -> UInt32 { s.map { intern($0) } ?? absentString }
        mutating func writeLE<T: FixedWidthInteger>(_ v: T) { var le = v.littleEndian; withUnsafeBytes(of: &le) { bytes.append(contentsOf: $0) } }
        mutating func varint(_ v: UInt64) {
            var x = v
            while x >= 0x80 { bytes.append(UInt8(x & 0x7F) | 0x80); x >>= 7 }
            bytes.append(UInt8(x))
        }
        mutating func zigzag(_ v: Int64) { varint(UInt64(bitPattern: (v << 1) ^ (v >> 63))) }
        mutating func flushStringTable() {
            writeLE(UInt32(strings.count))
            for s in strings { let u = Array(s.utf8); writeLE(UInt32(u.count)); bytes.append(contentsOf: u) }
        }
    }

    private struct Reader {
        let raw: UnsafeRawBufferPointer
        var cursor = 4

        mutating func readLE<T: FixedWidthInteger>(_ type: T.Type) throws -> T {
            let size = MemoryLayout<T>.size
            guard cursor + size <= raw.count else { throw UsageSQLiteCacheStore.InternalError.corruptData("Truncated integer") }
            defer { cursor += size }
            return raw.loadUnaligned(fromByteOffset: cursor, as: T.self).littleEndian
        }
        mutating func varint() throws -> UInt64 {
            var res: UInt64 = 0, shift: UInt64 = 0
            while cursor < raw.count {
                let b = raw[cursor]; cursor += 1
                if shift == 63 {
                    guard b <= 0x01 else { throw UsageSQLiteCacheStore.InternalError.corruptData("Malformed varint") }
                    return res | (UInt64(b) << 63)
                }
                res |= UInt64(b & 0x7F) << shift
                if (b & 0x80) == 0 { return res }
                shift += 7
            }
            throw UsageSQLiteCacheStore.InternalError.corruptData("Truncated varint")
        }
        mutating func zigzag() throws -> Int64 { let n = try varint(); return Int64(bitPattern: (n >> 1) ^ (0 &- (n & 1))) }
        mutating func stringTable() throws -> [String] {
            let count = Int(try readLE(UInt32.self))
            guard count <= 1_000_000 else { throw UsageSQLiteCacheStore.InternalError.corruptData("String table too large") }
            var out: [String] = []; out.reserveCapacity(count)
            for _ in 0..<count {
                let len = Int(try readLE(UInt32.self))
                guard len >= 0, cursor + len <= raw.count else { throw UsageSQLiteCacheStore.InternalError.corruptData("Truncated string") }
                let slice = UnsafeRawBufferPointer(rebasing: raw[cursor..<(cursor + len)])
                out.append(String(decoding: slice.bindMemory(to: UInt8.self), as: UTF8.self))
                cursor += len
            }
            return out
        }
    }

    static func encodeTurns(_ turns: [RawUsageTurn], cursorIdxSum: Int64? = nil, cursorMetaBytesSum: Int64? = nil) -> Data {
        var w = Writer()
        w.bytes.reserveCapacity(64 + turns.count * 44)
        var recs: [(flags: UInt32, conv: UInt32, model: UInt32, label: UInt32, resp: UInt32, t: RawUsageTurn)] = []
        recs.reserveCapacity(turns.count)
        for t in turns {
            var f: UInt32 = (UInt32(encodeSurface(t.clientSurface)) & 0x7) << 13
            if t.timestamp != nil { f |= 1 << 0 }; if t.displayLabel != nil { f |= 1 << 1 }
            if t.thinkingTokens != nil { f |= 1 << 2 }; if t.cacheReadTokens != 0 { f |= 1 << 3 }
            if t.cacheWriteTokens != 0 { f |= 1 << 4 }; if t.cacheWrite1hTokens != 0 { f |= 1 << 5 }
            if t.ttftMs != nil { f |= 1 << 6 }; if t.streamingMs != nil { f |= 1 << 7 }
            if t.responseID != nil { f |= 1 << 8 }; if t.generationIndex != nil { f |= 1 << 9 }
            if t.hasNativeTiming { f |= 1 << 10 }; if t.hasExplicitCacheFields { f |= 1 << 11 }
            if t.source == .transcriptJSONL { f |= 1 << 12 }
            recs.append((f, w.intern(t.conversationID), w.intern(t.rawModelID), w.internOpt(t.displayLabel), w.internOpt(t.responseID), t))
        }
        w.writeLE(turnsMagic)
        if let idx = cursorIdxSum, let meta = cursorMetaBytesSum {
            w.bytes.append(1); w.writeLE(UInt64(bitPattern: idx)); w.writeLE(UInt64(bitPattern: meta))
        } else { w.bytes.append(0) }
        w.flushStringTable(); w.writeLE(UInt32(recs.count))
        for r in recs {
            let t = r.t
            w.writeLE(r.flags); w.writeLE(r.conv); w.writeLE(r.model); w.zigzag(Int64(t.stepIndex))
            w.varint(UInt64(bitPattern: t.inputTokens)); w.varint(UInt64(bitPattern: t.outputTokens))
            if (r.flags & (1 << 1)) != 0 { w.writeLE(r.label) }; if (r.flags & (1 << 8)) != 0 { w.writeLE(r.resp) }
            if let ts = t.timestamp { w.writeLE(ts.timeIntervalSince1970.bitPattern) }
            if let th = t.thinkingTokens { w.varint(UInt64(bitPattern: th)) }
            if (r.flags & (1 << 3)) != 0 { w.varint(UInt64(bitPattern: t.cacheReadTokens)) }
            if (r.flags & (1 << 4)) != 0 { w.varint(UInt64(bitPattern: t.cacheWriteTokens)) }
            if (r.flags & (1 << 5)) != 0 { w.varint(UInt64(bitPattern: t.cacheWrite1hTokens)) }
            if let ttft = t.ttftMs { w.zigzag(ttft) }; if let stream = t.streamingMs { w.zigzag(stream) }
            if let gen = t.generationIndex { w.zigzag(Int64(gen)) }
        }
        return Data(w.bytes)
    }

    static func decodeTurns(from data: Data, legacyDecoder: JSONDecoder) throws -> (turns: [RawUsageTurn], cursorIdxSum: Int64?, cursorMetaBytesSum: Int64?) {
        if readMagic(data) == turnsMagic {
            return try data.withUnsafeBytes { raw in
                var r = Reader(raw: raw)
                let hasCursor = try r.readLE(UInt8.self)
                var idxSum: Int64?, metaSum: Int64?
                if hasCursor == 1 { idxSum = Int64(bitPattern: try r.readLE(UInt64.self)); metaSum = Int64(bitPattern: try r.readLE(UInt64.self)) }
                else if hasCursor != 0 { throw UsageSQLiteCacheStore.InternalError.corruptData("Invalid cursor flag") }
                let strings = try r.stringTable()
                let count = Int(try r.readLE(UInt32.self))
                guard count <= 1_000_000 else { throw UsageSQLiteCacheStore.InternalError.corruptData("Turn count overflow") }
                var turns: [RawUsageTurn] = []; turns.reserveCapacity(count)
                for _ in 0..<count {
                    let f = try r.readLE(UInt32.self)
                    let conv = try reqStr(strings, try r.readLE(UInt32.self)), model = try reqStr(strings, try r.readLE(UInt32.self))
                    guard let stepIdx = Int(exactly: try r.zigzag()) else { throw UsageSQLiteCacheStore.InternalError.corruptData("stepIndex overflow") }
                    let inTok = Int64(bitPattern: try r.varint()), outTok = Int64(bitPattern: try r.varint())
                    let label = (f & (1 << 1)) != 0 ? try optStr(strings, try r.readLE(UInt32.self)) : nil
                    let resp = (f & (1 << 8)) != 0 ? try optStr(strings, try r.readLE(UInt32.self)) : nil
                    let ts = (f & (1 << 0)) != 0 ? Date(timeIntervalSince1970: Double(bitPattern: try r.readLE(UInt64.self))) : nil
                    let th = (f & (1 << 2)) != 0 ? Int64(bitPattern: try r.varint()) : nil
                    let cr = (f & (1 << 3)) != 0 ? Int64(bitPattern: try r.varint()) : 0
                    let cw = (f & (1 << 4)) != 0 ? Int64(bitPattern: try r.varint()) : 0
                    let cw1h = (f & (1 << 5)) != 0 ? Int64(bitPattern: try r.varint()) : 0
                    let ttft = (f & (1 << 6)) != 0 ? try r.zigzag() : nil
                    let stream = (f & (1 << 7)) != 0 ? try r.zigzag() : nil
                    var genIdx: Int?
                    if (f & (1 << 9)) != 0 {
                        guard let g = Int(exactly: try r.zigzag()) else { throw UsageSQLiteCacheStore.InternalError.corruptData("genIdx overflow") }
                        genIdx = g
                    }
                    turns.append(RawUsageTurn(
                        conversationID: conv, stepIndex: stepIdx, timestamp: ts, rawModelID: model, displayLabel: label,
                        inputTokens: inTok, outputTokens: outTok, thinkingTokens: th, cacheReadTokens: cr, cacheWriteTokens: cw, cacheWrite1hTokens: cw1h,
                        ttftMs: ttft, streamingMs: stream, hasNativeTiming: (f & (1 << 10)) != 0, hasExplicitCacheFields: (f & (1 << 11)) != 0,
                        source: (f & (1 << 12)) != 0 ? .transcriptJSONL : .sqliteProtobuf,
                        responseID: resp, generationIndex: genIdx, clientSurface: decodeSurface(UInt8((f >> 13) & 0x7))
                    ))
                }
                guard r.cursor == raw.count else { throw UsageSQLiteCacheStore.InternalError.corruptData("Trailing bytes in turns blob") }
                return (turns, idxSum, metaSum)
            }
        }
        if data.first == 0x5B { return (try legacyDecoder.decode([RawUsageTurn].self, from: data), nil, nil) }
        throw UsageSQLiteCacheStore.InternalError.corruptData("Invalid turns blob magic header")
    }

    static func encodeSummaryRows(_ rows: [UsageCachedSummaryRow]) -> Data {
        var w = Writer()
        w.bytes.reserveCapacity(32 + rows.count * 32)
        var packed: [(c: UInt32, t: UInt32, ws: UInt32, p: UInt32, a: UInt32, d: UInt32, m: UInt32, row: UsageCachedSummaryRow)] = []
        packed.reserveCapacity(rows.count)
        for row in rows {
            let m = row.metadata
            packed.append((w.intern(m.conversationID), w.internOpt(m.title), w.internOpt(m.workspaceURI),
                           w.internOpt(m.parentConversationID), w.internOpt(m.agentName), w.internOpt(row.appDataDir), w.internOpt(row.lastModifiedTime), row))
        }
        w.writeLE(summariesMagic); w.flushStringTable(); w.writeLE(UInt32(packed.count))
        for p in packed {
            w.writeLE(p.c); w.writeLE(p.t); w.writeLE(p.ws); w.writeLE(p.p); w.writeLE(p.a); w.writeLE(p.d); w.writeLE(p.m)
            w.varint(UInt64(max(0, p.row.metadata.nestingDepth)))
            w.bytes.append(encodeSurface(p.row.metadata.clientSurface)); w.bytes.append(encodeSurface(p.row.scanRootSurface))
        }
        return Data(w.bytes)
    }

    static func decodeSummaryRows(from data: Data, legacyDecoder: JSONDecoder) throws -> [UsageCachedSummaryRow] {
        if readMagic(data) == summariesMagic {
            return try data.withUnsafeBytes { raw in
                var r = Reader(raw: raw)
                let strings = try r.stringTable()
                let count = Int(try r.readLE(UInt32.self))
                guard count <= 1_000_000 else { throw UsageSQLiteCacheStore.InternalError.corruptData("Summary count overflow") }
                var rows: [UsageCachedSummaryRow] = []; rows.reserveCapacity(count)
                for _ in 0..<count {
                    let conv = try reqStr(strings, try r.readLE(UInt32.self)), title = try optStr(strings, try r.readLE(UInt32.self))
                    let ws = try optStr(strings, try r.readLE(UInt32.self)), parent = try optStr(strings, try r.readLE(UInt32.self))
                    let agent = try optStr(strings, try r.readLE(UInt32.self)), dir = try optStr(strings, try r.readLE(UInt32.self))
                    let mod = try optStr(strings, try r.readLE(UInt32.self)), depth = Int(clamping: try r.varint())
                    let surface = decodeSurface(try r.readLE(UInt8.self)) ?? .unknown, rootSurface = decodeSurface(try r.readLE(UInt8.self)) ?? .unknown
                    rows.append(UsageCachedSummaryRow(
                        metadata: UsageConversationMetadata(
                            conversationID: conv, title: title, workspaceURI: ws, parentConversationID: parent,
                            nestingDepth: depth, agentName: agent, clientSurface: surface
                        ),
                        scanRootSurface: rootSurface, appDataDir: dir, lastModifiedTime: mod
                    ))
                }
                guard r.cursor == raw.count else { throw UsageSQLiteCacheStore.InternalError.corruptData("Trailing bytes in summary blob") }
                return rows
            }
        }
        if data.first == 0x5B { return try legacyDecoder.decode([UsageCachedSummaryRow].self, from: data) }
        throw UsageSQLiteCacheStore.InternalError.corruptData("Invalid summary blob magic header")
    }

    private static func readMagic(_ data: Data) -> UInt32? {
        guard data.count >= 4 else { return nil }
        return data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 0, as: UInt32.self).littleEndian }
    }
    private static func reqStr(_ table: [String], _ idx: UInt32) throws -> String {
        guard Int(idx) < table.count else { throw UsageSQLiteCacheStore.InternalError.corruptData("String index OOB") }
        return table[Int(idx)]
    }
    private static func optStr(_ table: [String], _ idx: UInt32) throws -> String? { idx == absentString ? nil : try reqStr(table, idx) }
    private static func encodeSurface(_ s: UsageClientSurface?) -> UInt8 {
        switch s { case nil: 0; case .antigravity: 1; case .antigravityCLI: 2; case .antigravityIDE: 3; case .antigravityACP: 4; case .unknown: 5 }
    }
    private static func decodeSurface(_ c: UInt8) -> UsageClientSurface? {
        switch c { case 0: nil; case 1: .antigravity; case 2: .antigravityCLI; case 3: .antigravityIDE; case 4: .antigravityACP; default: .unknown }
    }
}

// MARK: - Incremental SQLite WAL Cache Store

internal final class UsageSQLiteCacheStore: @unchecked Sendable {
    private static let logger = Logger(subsystem: "dev.himalaya.infra", category: "UsageSQLiteCacheStore")
    private static let sqliteMagicBytes: [UInt8] = Array("SQLite format 3\0".utf8)
    private static let cachePermissions: mode_t = 0o600

    private static let walPragmasSQL = "PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; PRAGMA busy_timeout=2000; PRAGMA temp_store=MEMORY;"
    private static let createSchemaSQL = """
        CREATE TABLE IF NOT EXISTS cache_meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS db_entries (path_key TEXT PRIMARY KEY, db_inode INTEGER NOT NULL, db_mtime_ns INTEGER NOT NULL, db_size INTEGER NOT NULL, wal_mtime_ns INTEGER, wal_size INTEGER, max_step_index INTEGER, completed_step_count INTEGER, is_foreign INTEGER NOT NULL, turns_blob BLOB NOT NULL);
        CREATE TABLE IF NOT EXISTS transcript_entries (path_key TEXT PRIMARY KEY, inode INTEGER NOT NULL, mtime_ns INTEGER NOT NULL, size INTEGER NOT NULL, parsed_byte_offset INTEGER NOT NULL, last_inherited_model TEXT, pruned_by_db_conv_id TEXT, turns_blob BLOB NOT NULL);
        CREATE TABLE IF NOT EXISTS summary_entries (path_key TEXT PRIMARY KEY, db_inode INTEGER NOT NULL, db_mtime_ns INTEGER NOT NULL, db_size INTEGER NOT NULL, wal_mtime_ns INTEGER, wal_size INTEGER, rows_blob BLOB NOT NULL);
        """
    private static let upsertMetaSQL = "INSERT INTO cache_meta (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value;"
    private static let upsertDBEntrySQL = "INSERT INTO db_entries (path_key, db_inode, db_mtime_ns, db_size, wal_mtime_ns, wal_size, max_step_index, completed_step_count, is_foreign, turns_blob) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?) ON CONFLICT(path_key) DO UPDATE SET db_inode=excluded.db_inode, db_mtime_ns=excluded.db_mtime_ns, db_size=excluded.db_size, wal_mtime_ns=excluded.wal_mtime_ns, wal_size=excluded.wal_size, max_step_index=excluded.max_step_index, completed_step_count=excluded.completed_step_count, is_foreign=excluded.is_foreign, turns_blob=excluded.turns_blob;"
    private static let upsertTranscriptEntrySQL = "INSERT INTO transcript_entries (path_key, inode, mtime_ns, size, parsed_byte_offset, last_inherited_model, pruned_by_db_conv_id, turns_blob) VALUES (?, ?, ?, ?, ?, ?, ?, ?) ON CONFLICT(path_key) DO UPDATE SET inode=excluded.inode, mtime_ns=excluded.mtime_ns, size=excluded.size, parsed_byte_offset=excluded.parsed_byte_offset, last_inherited_model=excluded.last_inherited_model, pruned_by_db_conv_id=excluded.pruned_by_db_conv_id, turns_blob=excluded.turns_blob;"
    private static let upsertSummaryEntrySQL = "INSERT INTO summary_entries (path_key, db_inode, db_mtime_ns, db_size, wal_mtime_ns, wal_size, rows_blob) VALUES (?, ?, ?, ?, ?, ?, ?) ON CONFLICT(path_key) DO UPDATE SET db_inode=excluded.db_inode, db_mtime_ns=excluded.db_mtime_ns, db_size=excluded.db_size, wal_mtime_ns=excluded.wal_mtime_ns, wal_size=excluded.wal_size, rows_blob=excluded.rows_blob;"
    private static let selectSchemaVersionSQL = "SELECT value FROM cache_meta WHERE key = 'schema_version';"
    private static let selectDBEntriesSQL = "SELECT path_key, db_inode, db_mtime_ns, db_size, wal_mtime_ns, wal_size, max_step_index, completed_step_count, is_foreign, turns_blob FROM db_entries;"
    private static let selectTranscriptEntriesSQL = "SELECT path_key, inode, mtime_ns, size, parsed_byte_offset, last_inherited_model, pruned_by_db_conv_id, turns_blob FROM transcript_entries;"
    private static let selectSummaryEntriesSQL = "SELECT path_key, db_inode, db_mtime_ns, db_size, wal_mtime_ns, wal_size, rows_blob FROM summary_entries;"

    fileprivate enum InternalError: Error {
        case sqlite(code: Int32, message: String), corruptData(String), io(code: Int32, detail: String)
        var isCorruption: Bool { switch self { case .sqlite(let c, _): c == SQLITE_CORRUPT || c == SQLITE_NOTADB; case .corruptData: true; case .io: false } }
    }
    private enum PathValidationOutcome { case readMissing, readPresent(walOrShmPresent: Bool), writeReady(primaryExists: Bool, primaryInode: UInt64?), ioFailure(code: Int32, path: String) }
    private enum HeaderProbeOutcome { case sqlite3(inode: UInt64), nonSQLite, missing, ioError(Int32) }

    let fileURL: URL
    let expectedSchemaVersion: Int
    private let standardizedURL: URL, walURL: URL, shmURL: URL, journalURL: URL
    private let lock = NSLock()
    private var db: OpaquePointer?, openedFileInode: UInt64?, needsRebuild = false

    init(fileURL: URL, expectedSchemaVersion: Int) {
        self.fileURL = fileURL; self.expectedSchemaVersion = expectedSchemaVersion
        let std = fileURL.standardizedFileURL; self.standardizedURL = std
        self.walURL = URL(fileURLWithPath: std.path + "-wal", isDirectory: false)
        self.shmURL = URL(fileURLWithPath: std.path + "-shm", isDirectory: false)
        self.journalURL = URL(fileURLWithPath: std.path + "-journal", isDirectory: false)
    }
    deinit { if let handle = db { _ = sqlite3_close_v2(handle) } }

    func loadSnapshot() throws -> UsageCacheSnapshot { try lock.withLock { try loadSnapshotLocked() } }
    func applyDelta(_ delta: UsageCacheDelta, fullSnapshotIfRebuilding: () -> UsageCacheSnapshot) throws {
        try lock.withLock { try applyDeltaLocked(delta, fullSnapshotIfRebuilding: fullSnapshotIfRebuilding) }
    }
    var hasPendingRebuild: Bool { lock.withLock { needsRebuild } }
    func close() { lock.withLock { closeLocked() } }
    private func closeLocked() { if let h = db { _ = sqlite3_close_v2(h); db = nil } }

    private func loadSnapshotLocked() throws -> UsageCacheSnapshot {
        let walOrShmPresent: Bool
        switch try validateCachePaths(forWrite: false) {
        case .readMissing: closeLocked(); openedFileInode = nil; needsRebuild = false; return .empty(schemaVersion: expectedSchemaVersion)
        case .ioFailure(let code, let path): Self.logger.warning("Failed inspecting cache at \(path, privacy: .private) (\(code, privacy: .public))"); return scheduleRebuild()
        case .readPresent(let hasSidecars): walOrShmPresent = hasSidecars
        case .writeReady: return scheduleRebuild()
        }

        let fileInode: UInt64
        switch try probeSQLiteHeader(forRead: true) {
        case .missing: closeLocked(); openedFileInode = nil; needsRebuild = false; return .empty(schemaVersion: expectedSchemaVersion)
        case .nonSQLite, .ioError: return scheduleRebuild()
        case .sqlite3(let inode): fileInode = inode
        }

        do {
            let snapshot = try openAndReadSnapshot(immutable: false)
            if !walOrShmPresent { enforcePermissions0600BestEffort(paths: [shmURL.path]) }
            needsRebuild = false; openedFileInode = fileInode; return snapshot
        } catch let err as InternalError {
            if !walOrShmPresent, case .sqlite(let code, _) = err, (code == SQLITE_CANTOPEN || code == SQLITE_READONLY),
               let snapshot = try? openAndReadSnapshot(immutable: true) {
                needsRebuild = false; openedFileInode = fileInode; return snapshot
            }
            Self.logger.warning("Usage cache read failed: \(String(describing: err), privacy: .public); scheduling rebuild")
            return scheduleRebuild()
        } catch {
            Self.logger.warning("Unexpected error reading usage cache: \(error.localizedDescription, privacy: .public)"); return scheduleRebuild()
        }
    }

    private func scheduleRebuild() -> UsageCacheSnapshot { closeLocked(); needsRebuild = true; return .empty(schemaVersion: expectedSchemaVersion) }

    private func openAndReadSnapshot(immutable: Bool) throws -> UsageCacheSnapshot {
        let handle = try openSQLiteHandle(flags: SQLITE_OPEN_READONLY, immutable: immutable)
        defer { _ = sqlite3_close_v2(handle) }
        return try readSnapshot(from: handle)
    }

    private func applyDeltaLocked(_ delta: UsageCacheDelta, fullSnapshotIfRebuilding: () -> UsageCacheSnapshot) throws {
        guard case .writeReady(let primaryExists, let primaryInode) = try validateCachePaths(forWrite: true) else {
            needsRebuild = true; return
        }
        if delta.isEmpty && !needsRebuild { return }
        if needsRebuild || !primaryExists || (openedFileInode != nil && primaryInode != nil && openedFileInode != primaryInode) {
            closeLocked()
            try rebuildDatabaseLocked(baseSnapshot: (needsRebuild || openedFileInode != nil) ? fullSnapshotIfRebuilding() : nil, delta: delta)
            return
        }

        if db == nil {
            switch try probeSQLiteHeader(forRead: false) {
            case .sqlite3(let inode):
                do {
                    let handle = try openExistingReadWriteDatabase()
                    guard try verifySchemaMatches(on: handle) else {
                        _ = sqlite3_close_v2(handle)
                        try rebuildDatabaseLocked(baseSnapshot: fullSnapshotIfRebuilding(), delta: delta); return
                    }
                    db = handle; openedFileInode = inode
                } catch let err as InternalError where err.isCorruption {
                    try rebuildDatabaseLocked(baseSnapshot: fullSnapshotIfRebuilding(), delta: delta); return
                } catch { needsRebuild = true; return }
            case .nonSQLite: try rebuildDatabaseLocked(baseSnapshot: fullSnapshotIfRebuilding(), delta: delta); return
            case .missing: try rebuildDatabaseLocked(baseSnapshot: openedFileInode != nil ? fullSnapshotIfRebuilding() : nil, delta: delta); return
            case .ioError: needsRebuild = true; return
            }
        }

        guard let handle = db else { needsRebuild = true; return }
        do {
            try applyDeltaTransaction(on: handle, delta: delta); enforcePermissions0600BestEffort()
        } catch let err as InternalError where err.isCorruption {
            closeLocked(); try rebuildDatabaseLocked(baseSnapshot: fullSnapshotIfRebuilding(), delta: delta)
        } catch {
            Self.logger.error("Failed committing incremental usage cache delta: \(error.localizedDescription, privacy: .public)")
            closeLocked(); needsRebuild = true
        }
    }

    private func rebuildDatabaseLocked(baseSnapshot: UsageCacheSnapshot?, delta: UsageCacheDelta) throws {
        try rejectSymlink(at: standardizedURL)
        let parentDir = standardizedURL.deletingLastPathComponent()
        do { try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) }
        catch { needsRebuild = true; return }
        try rejectSymlink(at: parentDir)
        guard case .writeReady = try validateCachePaths(forWrite: true) else { needsRebuild = true; return }

        let merged = Self.merge(baseSnapshot: baseSnapshot, delta: delta, schemaVersion: expectedSchemaVersion)
        let tempURL = parentDir.appendingPathComponent(".\(standardizedURL.lastPathComponent).rebuild.\(UUID().uuidString)", isDirectory: false)
        let tempFD = open(tempURL.path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW, Self.cachePermissions)
        guard tempFD >= 0 else { needsRebuild = true; return }
        _ = fchmod(tempFD, Self.cachePermissions); _ = Darwin.close(tempFD)

        var renamed = false
        defer {
            if !renamed { _ = unlink(tempURL.path) }
            for suffix in ["-wal", "-shm", "-journal"] { _ = unlink(tempURL.path + suffix) }
        }

        do {
            let handle = try openSQLiteHandle(path: tempURL.path, flags: SQLITE_OPEN_READWRITE, immutable: false)
            var closed = false
            defer { if !closed { _ = sqlite3_close_v2(handle) } }
            try executeSQL(Self.walPragmasSQL, on: handle)
            try executeSQL(Self.createSchemaSQL, on: handle)
            try populateFullSnapshotTransaction(on: handle, snapshot: merged)
            try executeSQL("PRAGMA wal_checkpoint(TRUNCATE);", on: handle)
            let closeRC = sqlite3_close_v2(handle); closed = true
            if closeRC != SQLITE_OK { throw InternalError.sqlite(code: closeRC, message: "sqlite3_close_v2(\(closeRC))") }

            let syncFD = open(tempURL.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
            if syncFD >= 0 {
                _ = fchmod(syncFD, Self.cachePermissions)
                let syncRC = fsync(syncFD), err = errno; _ = Darwin.close(syncFD)
                if syncRC != 0 { throw InternalError.io(code: err, detail: "fsync failed") }
            }
        } catch {
            Self.logger.error("Failed building temporary SQLite usage cache: \(error.localizedDescription, privacy: .public)")
            needsRebuild = true; return
        }

        guard case .writeReady = try validateCachePaths(forWrite: true) else { needsRebuild = true; return }
        closeLocked()
        for sidecar in [walURL.path, shmURL.path, journalURL.path] {
            if case .regular = SQLiteSupport.lstatPath(sidecar) { _ = unlink(sidecar) }
        }
        guard rename(tempURL.path, standardizedURL.path) == 0 else { needsRebuild = true; return }
        renamed = true
        db = try? openExistingReadWriteDatabase()
        openedFileInode = { if case .regular(let snap) = SQLiteSupport.lstatPath(standardizedURL.path) { return snap.inode }; return nil }()
        needsRebuild = false; enforcePermissions0600BestEffort()
    }

    private static func mergeDict<V>(_ base: [String: V], deletes: [String], upserts: [String: V]) -> [String: V] {
        var out = base; for k in deletes { out.removeValue(forKey: k) }; for (k, v) in upserts { out[k] = v }; return out
    }

    private static func merge(baseSnapshot: UsageCacheSnapshot?, delta: UsageCacheDelta, schemaVersion: Int) -> UsageCacheSnapshot {
        let base = baseSnapshot ?? .empty(schemaVersion: schemaVersion)
        return UsageCacheSnapshot(
            schemaVersion: schemaVersion,
            databases: mergeDict(base.databases, deletes: delta.deletedDatabaseKeys, upserts: delta.upsertedDatabases),
            transcripts: mergeDict(base.transcripts, deletes: delta.deletedTranscriptKeys, upserts: delta.upsertedTranscripts),
            conversationSummaries: mergeDict(base.conversationSummaries, deletes: delta.deletedSummaryKeys, upserts: delta.upsertedSummaries)
        )
    }

    // MARK: - SQLite Open, Schema & Transactions

    private func openSQLiteHandle(path: String? = nil, flags: Int32, immutable: Bool) throws -> OpaquePointer {
        switch SQLiteSupport.openHandle(path: path ?? standardizedURL.path, flags: flags, immutable: immutable, busyTimeoutMs: immutable ? nil : 2000) {
        case .success(let h): return h
        case .failure(.busy): throw InternalError.sqlite(code: SQLITE_BUSY, message: "SQLite busy")
        case .failure(.sqlite(let code, let msg)): throw InternalError.sqlite(code: code, message: msg)
        }
    }

    private func openExistingReadWriteDatabase() throws -> OpaquePointer {
        let opened = try openSQLiteHandle(flags: SQLITE_OPEN_READWRITE, immutable: false)
        do { try executeSQL(Self.walPragmasSQL, on: opened); return opened }
        catch { _ = sqlite3_close_v2(opened); throw error }
    }

    private func verifySchemaMatches(on handle: OpaquePointer) throws -> Bool {
        guard try readStoredSchemaVersion(on: handle, throwOnMissing: false) == expectedSchemaVersion else { return false }
        for sql in [Self.upsertDBEntrySQL, Self.upsertTranscriptEntrySQL, Self.upsertSummaryEntrySQL] {
            var stmt: OpaquePointer?
            let rc = sqlite3_prepare_v2(handle, sql, -1, &stmt, nil)
            if let stmt { _ = sqlite3_finalize(stmt) }
            if rc == SQLITE_CORRUPT || rc == SQLITE_NOTADB { throw InternalError.sqlite(code: rc, message: SQLiteSupport.errorMessage(on: handle, code: rc)) }
            guard rc == SQLITE_OK else { return false }
        }
        return true
    }

    private func readStoredSchemaVersion(on handle: OpaquePointer, throwOnMissing: Bool) throws -> Int? {
        var stmt: OpaquePointer?
        let prepRC = sqlite3_prepare_v2(handle, Self.selectSchemaVersionSQL, -1, &stmt, nil)
        guard prepRC == SQLITE_OK, let active = stmt else {
            if let stmt { _ = sqlite3_finalize(stmt) }
            if throwOnMissing || prepRC == SQLITE_CORRUPT || prepRC == SQLITE_NOTADB {
                throw InternalError.sqlite(code: prepRC, message: SQLiteSupport.errorMessage(on: handle, code: prepRC))
            }
            return nil
        }
        defer { _ = sqlite3_finalize(active) }
        let stepRC = sqlite3_step(active)
        guard stepRC == SQLITE_ROW else {
            if stepRC == SQLITE_CORRUPT || stepRC == SQLITE_NOTADB { throw InternalError.sqlite(code: stepRC, message: SQLiteSupport.errorMessage(on: handle, code: stepRC)) }
            if throwOnMissing { throw InternalError.corruptData("Missing schema_version") }
            return nil
        }
        guard let raw = SQLiteSupport.columnText(active, index: 0), let parsed = Int(raw) else {
            if throwOnMissing { throw InternalError.corruptData("Invalid schema_version") }
            return nil
        }
        return parsed
    }

    private func readSnapshot(from handle: OpaquePointer) throws -> UsageCacheSnapshot {
        try executeSQL("BEGIN DEFERRED;", on: handle)
        var txActive = true
        defer { if txActive { _ = sqlite3_exec(handle, "ROLLBACK;", nil, nil, nil) } }
        guard try readStoredSchemaVersion(on: handle, throwOnMissing: true) == expectedSchemaVersion else {
            throw InternalError.corruptData("Schema version mismatch")
        }
        let decoder = JSONDecoder()

        let databases = try readRows(from: handle, sql: Self.selectDBEntriesSQL) { stmt in
            guard let key = SQLiteSupport.columnText(stmt, index: 0), let fp = try Self.readDBFingerprint(stmt, startIndex: 1),
                  let isForeignRaw = Self.colReqInt64(stmt, 8), let blob = SQLiteSupport.columnBlobData(stmt, index: 9) else {
                throw InternalError.corruptData("Malformed db_entries row")
            }
            let decoded = try UsageCacheBinaryCodec.decodeTurns(from: blob, legacyDecoder: decoder)
            return (key, UsageCachedDatabaseEntry(
                fingerprint: fp, turns: decoded.turns, maxStepIndex: try Self.colOptInt(stmt, 6),
                completedStepCount: try Self.colOptInt(stmt, 7), isForeign: isForeignRaw != 0,
                cursorIdxSum: decoded.cursorIdxSum, cursorMetaBytesSum: decoded.cursorMetaBytesSum
            ))
        }

        let transcripts = try readRows(from: handle, sql: Self.selectTranscriptEntriesSQL) { stmt in
            guard let key = SQLiteSupport.columnText(stmt, index: 0), let rawInode = Self.colReqInt64(stmt, 1),
                  let mtime = Self.colReqInt64(stmt, 2), let size = Self.colReqInt64(stmt, 3),
                  let offset = Self.colReqInt64(stmt, 4), let blob = SQLiteSupport.columnBlobData(stmt, index: 7) else {
                throw InternalError.corruptData("Malformed transcript_entries row")
            }
            let decoded = try UsageCacheBinaryCodec.decodeTurns(from: blob, legacyDecoder: decoder)
            return (key, UsageCachedTranscriptEntry(
                fingerprint: UsageTranscriptFingerprint(inode: UInt64(bitPattern: rawInode), mtimeNs: mtime, size: size),
                turns: decoded.turns, parsedByteOffset: offset,
                lastInheritedModel: try Self.colOptText(stmt, 5), prunedByDBConversationID: try Self.colOptText(stmt, 6)
            ))
        }

        let summaries = try readRows(from: handle, sql: Self.selectSummaryEntriesSQL) { stmt in
            guard let key = SQLiteSupport.columnText(stmt, index: 0), let fp = try Self.readDBFingerprint(stmt, startIndex: 1),
                  let blob = SQLiteSupport.columnBlobData(stmt, index: 6) else {
                throw InternalError.corruptData("Malformed summary_entries row")
            }
            return (key, UsageCachedSummaryDBEntry(fingerprint: fp, rows: try UsageCacheBinaryCodec.decodeSummaryRows(from: blob, legacyDecoder: decoder)))
        }

        try executeSQL("COMMIT;", on: handle); txActive = false
        return UsageCacheSnapshot(schemaVersion: expectedSchemaVersion, databases: databases, transcripts: transcripts, conversationSummaries: summaries)
    }

    private func readRows<V>(from handle: OpaquePointer, sql: String, decodeRow: (OpaquePointer) throws -> (String, V)) throws -> [String: V] {
        let active = try prepareStatement(sql, on: handle)
        defer { _ = sqlite3_finalize(active) }
        var out: [String: V] = [:]
        while true {
            let rc = sqlite3_step(active)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw InternalError.sqlite(code: rc, message: SQLiteSupport.errorMessage(on: handle, code: rc)) }
            do { let (k, v) = try decodeRow(active); out[k] = v }
            catch let err as InternalError { throw err }
            catch { throw InternalError.corruptData("Failed decoding cache blob: \(error.localizedDescription)") }
        }
        return out
    }

    private func populateFullSnapshotTransaction(on handle: OpaquePointer, snapshot: UsageCacheSnapshot) throws {
        try inImmediateTransaction(on: handle) {
            let metaStmt = try prepareStatement(Self.upsertMetaSQL, on: handle)
            defer { _ = sqlite3_finalize(metaStmt) }
            try checkOK(SQLiteSupport.bindText(metaStmt, index: 1, value: "schema_version"), on: handle)
            try checkOK(SQLiteSupport.bindText(metaStmt, index: 2, value: String(expectedSchemaVersion)), on: handle)
            try stepDone(metaStmt, on: handle)
            try upsertAll(databases: snapshot.databases, transcripts: snapshot.transcripts, summaries: snapshot.conversationSummaries, on: handle)
        }
    }

    private func applyDeltaTransaction(on handle: OpaquePointer, delta: UsageCacheDelta) throws {
        try inImmediateTransaction(on: handle) {
            for (keys, table) in [(delta.deletedDatabaseKeys, "db_entries"), (delta.deletedTranscriptKeys, "transcript_entries"), (delta.deletedSummaryKeys, "summary_entries")] {
                try deleteKeys(keys, table: table, on: handle)
            }
            try upsertAll(databases: delta.upsertedDatabases, transcripts: delta.upsertedTranscripts, summaries: delta.upsertedSummaries, on: handle)
        }
    }

    private func inImmediateTransaction(on handle: OpaquePointer, _ body: () throws -> Void) throws {
        try executeSQL("BEGIN IMMEDIATE;", on: handle)
        var inTx = true
        defer { if inTx { _ = sqlite3_exec(handle, "ROLLBACK;", nil, nil, nil) } }
        try body(); try executeSQL("COMMIT;", on: handle); inTx = false
    }

    private func deleteKeys(_ keys: [String], table: String, on handle: OpaquePointer) throws {
        guard !keys.isEmpty else { return }
        let active = try prepareStatement("DELETE FROM \(table) WHERE path_key = ?;", on: handle)
        defer { _ = sqlite3_finalize(active) }
        for key in keys {
            _ = sqlite3_reset(active); _ = sqlite3_clear_bindings(active)
            try checkOK(SQLiteSupport.bindText(active, index: 1, value: key), on: handle)
            try stepDone(active, on: handle)
        }
    }

    private func upsertAll(
        databases: [String: UsageCachedDatabaseEntry], transcripts: [String: UsageCachedTranscriptEntry],
        summaries: [String: UsageCachedSummaryDBEntry], on handle: OpaquePointer
    ) throws {
        try upsertEntries(databases, sql: Self.upsertDBEntrySQL, on: handle) { stmt, key, e in
            let blob = UsageCacheBinaryCodec.encodeTurns(e.turns, cursorIdxSum: e.cursorIdxSum, cursorMetaBytesSum: e.cursorMetaBytesSum)
            try checkOK(SQLiteSupport.bindText(stmt, index: 1, value: key), on: handle)
            try bindDBFingerprint(stmt, startIndex: 2, fp: e.fingerprint, on: handle)
            try checkOK(SQLiteSupport.bindOptionalInt64(stmt, index: 7, value: e.maxStepIndex.map(Int64.init)), on: handle)
            try checkOK(SQLiteSupport.bindOptionalInt64(stmt, index: 8, value: e.completedStepCount.map(Int64.init)), on: handle)
            try checkOK(sqlite3_bind_int64(stmt, 9, e.isForeign ? 1 : 0), on: handle)
            try checkOK(SQLiteSupport.bindBlob(stmt, index: 10, data: blob), on: handle)
        }
        try upsertEntries(transcripts, sql: Self.upsertTranscriptEntrySQL, on: handle) { stmt, key, e in
            try checkOK(SQLiteSupport.bindText(stmt, index: 1, value: key), on: handle)
            try checkOK(sqlite3_bind_int64(stmt, 2, Int64(bitPattern: e.fingerprint.inode)), on: handle)
            try checkOK(sqlite3_bind_int64(stmt, 3, e.fingerprint.mtimeNs), on: handle)
            try checkOK(sqlite3_bind_int64(stmt, 4, e.fingerprint.size), on: handle)
            try checkOK(sqlite3_bind_int64(stmt, 5, e.parsedByteOffset), on: handle)
            try checkOK(SQLiteSupport.bindOptionalText(stmt, index: 6, value: e.lastInheritedModel), on: handle)
            try checkOK(SQLiteSupport.bindOptionalText(stmt, index: 7, value: e.prunedByDBConversationID), on: handle)
            try checkOK(SQLiteSupport.bindBlob(stmt, index: 8, data: UsageCacheBinaryCodec.encodeTurns(e.turns)), on: handle)
        }
        try upsertEntries(summaries, sql: Self.upsertSummaryEntrySQL, on: handle) { stmt, key, e in
            try checkOK(SQLiteSupport.bindText(stmt, index: 1, value: key), on: handle)
            try bindDBFingerprint(stmt, startIndex: 2, fp: e.fingerprint, on: handle)
            try checkOK(SQLiteSupport.bindBlob(stmt, index: 7, data: UsageCacheBinaryCodec.encodeSummaryRows(e.rows)), on: handle)
        }
    }

    private func upsertEntries<V>(_ entries: [String: V], sql: String, on handle: OpaquePointer, bindRow: (OpaquePointer, String, V) throws -> Void) throws {
        guard !entries.isEmpty else { return }
        let active = try prepareStatement(sql, on: handle)
        defer { _ = sqlite3_finalize(active) }
        for (key, entry) in entries {
            _ = sqlite3_reset(active); _ = sqlite3_clear_bindings(active)
            try bindRow(active, key, entry); try stepDone(active, on: handle)
        }
    }

    // MARK: - POSIX Path Security, Header Probe & Permissions

    private func rejectSymlink(at url: URL) throws {
        do { try AtomicFileStore.rejectIfSymlink(at: url) }
        catch let error as AtomicFileStoreError {
            if case .symlinkRejected(let p) = error { throw AntigravityUsageCollectorError.storageCorrupted("Symlink rejected at cache path \(p)") }
            throw AntigravityUsageCollectorError.storageCorrupted(error.localizedDescription)
        }
    }

    private func validateCachePaths(forWrite: Bool) throws -> PathValidationOutcome {
        try rejectSymlink(at: standardizedURL)
        var primaryExists = false, walOrShmPresent = false, primaryInode: UInt64?
        for (path, isPrimary, isWalOrShm) in [(standardizedURL.path, true, false), (walURL.path, false, true), (shmURL.path, false, true), (journalURL.path, false, false)] {
            var st = stat()
            if lstat(path, &st) == 0 {
                let ft = st.st_mode & S_IFMT
                guard ft != S_IFLNK else { throw AntigravityUsageCollectorError.storageCorrupted("Symlink rejected at cache path \(path)") }
                guard ft == S_IFREG else { throw AntigravityUsageCollectorError.storageCorrupted("Non-regular file at cache path \(path)") }
                if isPrimary { primaryExists = true; primaryInode = UInt64(st.st_ino) }
                else if !forWrite && isWalOrShm {
                    walOrShmPresent = true
                    let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
                    if fd >= 0 {
                        var fst = stat(); let isReg = fstat(fd, &fst) == 0 && (fst.st_mode & S_IFMT) == S_IFREG; _ = Darwin.close(fd)
                        if !isReg { throw AntigravityUsageCollectorError.storageCorrupted("Non-regular file at cache path \(path)") }
                    } else {
                        let err = errno
                        if err == EACCES || err == EPERM { throw AntigravityUsageCollectorError.permissionDenied(path) }
                        if err == ELOOP { throw AntigravityUsageCollectorError.storageCorrupted("Symlink rejected at cache path \(path)") }
                    }
                }
            } else {
                let err = errno
                if err == ELOOP { throw AntigravityUsageCollectorError.storageCorrupted("Symlink loop rejected at cache path \(path)") }
                if forWrite { if err != ENOENT { return .ioFailure(code: err, path: path) } }
                else {
                    if err == EACCES || err == EPERM { throw AntigravityUsageCollectorError.permissionDenied(path) }
                    if isPrimary && err != ENOENT && err != ENOTDIR { return .ioFailure(code: err, path: path) }
                }
            }
        }
        return forWrite ? .writeReady(primaryExists: primaryExists, primaryInode: primaryInode)
            : (primaryExists ? .readPresent(walOrShmPresent: walOrShmPresent) : .readMissing)
    }

    private func probeSQLiteHeader(forRead: Bool) throws -> HeaderProbeOutcome {
        let fd = open(standardizedURL.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else {
            let err = errno
            if err == ENOENT || err == ENOTDIR { return .missing }
            if err == ELOOP { throw AntigravityUsageCollectorError.storageCorrupted("Symlink rejected at cache path \(standardizedURL.path)") }
            if (err == EACCES || err == EPERM) && forRead { throw AntigravityUsageCollectorError.permissionDenied(standardizedURL.path) }
            return .ioError(err)
        }
        defer { _ = Darwin.close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0 else { return .ioError(errno) }
        guard (st.st_mode & S_IFMT) == S_IFREG else { throw AntigravityUsageCollectorError.storageCorrupted("Non-regular file at cache path \(standardizedURL.path)") }
        var header = [UInt8](repeating: 0, count: Self.sqliteMagicBytes.count), bytesRead = 0
        while bytesRead < header.count {
            let n = header.withUnsafeMutableBytes { read(fd, $0.baseAddress!.advanced(by: bytesRead), $0.count - bytesRead) }
            if n < 0 { if errno == EINTR { continue }; return .ioError(errno) }
            if n == 0 { break }; bytesRead += n
        }
        return (bytesRead == Self.sqliteMagicBytes.count && header == Self.sqliteMagicBytes) ? .sqlite3(inode: UInt64(st.st_ino)) : .nonSQLite
    }

    private func enforcePermissions0600BestEffort(paths: [String]? = nil) {
        for path in paths ?? [standardizedURL.path, walURL.path, shmURL.path] {
            let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
            guard fd >= 0 else { continue }
            var st = stat()
            if fstat(fd, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG && (st.st_mode & 0o777) != Self.cachePermissions { _ = fchmod(fd, Self.cachePermissions) }
            _ = Darwin.close(fd)
        }
    }

    // MARK: - SQLite Statement & Column Helpers

    private func prepareStatement(_ sql: String, on handle: OpaquePointer) throws -> OpaquePointer {
        var stmt: OpaquePointer?; let rc = sqlite3_prepare_v2(handle, sql, -1, &stmt, nil)
        guard rc == SQLITE_OK, let active = stmt else {
            if let stmt { _ = sqlite3_finalize(stmt) }
            throw InternalError.sqlite(code: rc, message: SQLiteSupport.errorMessage(on: handle, code: rc))
        }
        return active
    }
    private func executeSQL(_ sql: String, on handle: OpaquePointer) throws {
        try checkOK(sqlite3_exec(handle, sql, nil, nil, nil), on: handle)
    }
    private func checkOK(_ rc: Int32, on handle: OpaquePointer) throws {
        if rc != SQLITE_OK { throw InternalError.sqlite(code: rc, message: SQLiteSupport.errorMessage(on: handle, code: rc)) }
    }
    private func stepDone(_ stmt: OpaquePointer, on handle: OpaquePointer) throws {
        let rc = sqlite3_step(stmt)
        if rc != SQLITE_DONE { throw InternalError.sqlite(code: rc, message: SQLiteSupport.errorMessage(on: handle, code: rc)) }
    }
    private func bindDBFingerprint(_ stmt: OpaquePointer, startIndex idx: Int32, fp: UsageDatabaseFingerprint, on handle: OpaquePointer) throws {
        for (offset, val) in [Int64(bitPattern: fp.dbInode), fp.dbMtimeNs, fp.dbSize].enumerated() {
            try checkOK(sqlite3_bind_int64(stmt, idx + Int32(offset), val), on: handle)
        }
        try checkOK(SQLiteSupport.bindOptionalInt64(stmt, index: idx + 3, value: fp.walMtimeNs), on: handle)
        try checkOK(SQLiteSupport.bindOptionalInt64(stmt, index: idx + 4, value: fp.walSize), on: handle)
    }
    private static func readDBFingerprint(_ stmt: OpaquePointer, startIndex idx: Int32) throws -> UsageDatabaseFingerprint? {
        guard let rawInode = colReqInt64(stmt, idx), let mtime = colReqInt64(stmt, idx + 1), let size = colReqInt64(stmt, idx + 2) else { return nil }
        return UsageDatabaseFingerprint(dbInode: UInt64(bitPattern: rawInode), dbMtimeNs: mtime, dbSize: size, walMtimeNs: try colOptInt64(stmt, idx + 3), walSize: try colOptInt64(stmt, idx + 4))
    }
    private static func colOptText(_ stmt: OpaquePointer, _ idx: Int32) throws -> String? {
        let t = sqlite3_column_type(stmt, idx); if t == SQLITE_NULL { return nil }
        guard t == SQLITE_TEXT, let v = SQLiteSupport.columnText(stmt, index: idx) else { throw InternalError.corruptData("Non-TEXT at \(idx)") }
        return v
    }
    private static func colReqInt64(_ stmt: OpaquePointer, _ idx: Int32) -> Int64? {
        sqlite3_column_type(stmt, idx) == SQLITE_INTEGER ? sqlite3_column_int64(stmt, idx) : nil
    }
    private static func colOptInt64(_ stmt: OpaquePointer, _ idx: Int32) throws -> Int64? {
        let t = sqlite3_column_type(stmt, idx); if t == SQLITE_NULL { return nil }
        guard t == SQLITE_INTEGER else { throw InternalError.corruptData("Non-INTEGER at \(idx)") }
        return sqlite3_column_int64(stmt, idx)
    }
    private static func colOptInt(_ stmt: OpaquePointer, _ idx: Int32) throws -> Int? {
        guard let raw = try colOptInt64(stmt, idx) else { return nil }
        guard let narrowed = Int(exactly: raw) else { throw InternalError.corruptData("Int overflow at \(idx)") }
        return narrowed
    }
}

import Darwin
import Foundation
import HimalayaCore
import HimalayaInfra
import SQLite3
import Testing

@Suite("UsageInfra: AntigravityUsageCollector & ModelPricingService Tests")
struct UsageInfraTests {

    // MARK: - Isolated Temp Directory & Protobuf Wire Helpers

    private static let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private static func makeTempDir(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-usage-infra-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func encodeVarint(_ value: UInt64) -> [UInt8] {
        var v = value
        var out: [UInt8] = []
        repeat {
            var byte = UInt8(v & 0x7F)
            v >>= 7
            if v != 0 {
                byte |= 0x80
            }
            out.append(byte)
        } while v != 0
        return out
    }

    private static func encodeTag(fieldNumber: UInt32, wireType: UInt8) -> [UInt8] {
        encodeVarint((UInt64(fieldNumber) << 3) | UInt64(wireType & 0x07))
    }

    private static func varintField(_ fieldNumber: UInt32, _ value: UInt64) -> [UInt8] {
        encodeTag(fieldNumber: fieldNumber, wireType: 0) + encodeVarint(value)
    }

    private static func signedVarintField(_ fieldNumber: UInt32, _ value: Int64) -> [UInt8] {
        varintField(fieldNumber, UInt64(bitPattern: value))
    }

    private static func lengthDelimitedField(_ fieldNumber: UInt32, _ payload: [UInt8]) -> [UInt8] {
        encodeTag(fieldNumber: fieldNumber, wireType: 2) + encodeVarint(UInt64(payload.count)) + payload
    }

    private static func stringField(_ fieldNumber: UInt32, _ value: String) -> [UInt8] {
        lengthDelimitedField(fieldNumber, Array(value.utf8))
    }

    private static func makeStepMetadataBlob(
        epochSeconds: Int64,
        nanos: Int64 = 0,
        generationIndex: Int?,
        omitZeroTag3: Bool = false
    ) -> Data {
        var bytes: [UInt8] = []
        let tsMsg = signedVarintField(1, epochSeconds) + signedVarintField(2, nanos)
        bytes += lengthDelimitedField(1, tsMsg)
        if let generationIndex {
            var tag20Msg: [UInt8] = varintField(1, 1) + varintField(2, 42) + varintField(4, 1)
            if !(omitZeroTag3 && generationIndex == 0) {
                tag20Msg += varintField(3, UInt64(generationIndex))
            }
            bytes += lengthDelimitedField(20, tag20Msg)
        }
        return Data(bytes)
    }

    private static func makeGenMetadataBlob(
        canonicalModel: String? = "gemini-4-neon",
        displayLabel: String? = "Gemini 4 Neon (High)",
        ttftMs: Int64? = 1_250,
        streamingMs: Int64? = 4_500,
        modelEnum: Int64 = 532,
        inputTokens: Int64 = 15_000,
        outputTokens: Int64 = 1_200,
        cacheWriteTokens: Int64 = 0,
        cacheReadTokens: Int64 = 85_000,
        vendorEnumTag6: Int64? = 24,
        thinkingTokens: Int64? = 500,
        responseOutputTokens: Int64? = 700,
        responseId: String? = "resp-0",
        includeCacheFields: Bool = true
    ) -> Data {
        var usageMsg: [UInt8] = []
        usageMsg += signedVarintField(1, modelEnum)
        usageMsg += signedVarintField(2, inputTokens)
        usageMsg += signedVarintField(3, outputTokens)
        if includeCacheFields {
            if cacheWriteTokens > 0 {
                usageMsg += signedVarintField(4, cacheWriteTokens)
            }
            usageMsg += signedVarintField(5, cacheReadTokens)
        }
        if let vendorEnumTag6 {
            usageMsg += signedVarintField(6, vendorEnumTag6)
        }
        if let thinkingTokens {
            usageMsg += signedVarintField(9, thinkingTokens)
        }
        if let responseOutputTokens {
            usageMsg += signedVarintField(10, responseOutputTokens)
        }
        if let responseId {
            usageMsg += stringField(11, responseId)
        }

        var responseMsg: [UInt8] = []
        if let canonicalModel {
            responseMsg += stringField(19, canonicalModel)
        }
        if let displayLabel {
            responseMsg += stringField(21, displayLabel)
        }
        if let ttftMs {
            let dur = signedVarintField(1, ttftMs / 1_000)
                + signedVarintField(2, (ttftMs % 1_000) * 1_000_000)
            responseMsg += lengthDelimitedField(11, dur)
        }
        if let streamingMs {
            let dur = signedVarintField(1, streamingMs / 1_000)
                + signedVarintField(2, (streamingMs % 1_000) * 1_000_000)
            responseMsg += lengthDelimitedField(12, dur)
        }
        responseMsg += lengthDelimitedField(4, usageMsg)

        return Data(lengthDelimitedField(1, responseMsg))
    }

    // MARK: - SQLite Fixture Helpers (Strictly Inside Isolated Temp Directories)

    private static func openWritableDB(at url: URL) throws -> OpaquePointer {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        var db: OpaquePointer?
        let rc = sqlite3_open_v2(
            url.path,
            &db,
            SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE,
            nil
        )
        guard rc == SQLITE_OK, let handle = db else {
            if let db { _ = sqlite3_close(db) }
            throw NSError(domain: "UsageInfraTests", code: Int(rc))
        }
        return handle
    }

    private static func execSQL(_ db: OpaquePointer, _ sql: String) throws {
        var errMsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errMsg)
        if rc != SQLITE_OK {
            let detail = errMsg.map { String(cString: $0) } ?? "SQLite error \(rc)"
            if let errMsg { sqlite3_free(errMsg) }
            throw NSError(domain: "UsageInfraTests", code: Int(rc), userInfo: [NSLocalizedDescriptionKey: detail])
        }
    }

    private static func createAntigravitySchema(_ db: OpaquePointer) throws {
        try execSQL(
            db,
            """
            CREATE TABLE steps (
                idx INTEGER PRIMARY KEY,
                step_type INTEGER NOT NULL DEFAULT 0,
                status INTEGER NOT NULL DEFAULT 0,
                metadata BLOB
            );
            CREATE TABLE gen_metadata (
                idx INTEGER PRIMARY KEY,
                data BLOB,
                size INTEGER NOT NULL DEFAULT 0
            );
            """
        )
    }

    private static func insertStep(
        _ db: OpaquePointer,
        idx: Int64,
        stepType: Int64,
        status: Int64,
        metadata: Data
    ) throws {
        var stmt: OpaquePointer?
        defer { _ = sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(
            db,
            "INSERT INTO steps (idx, step_type, status, metadata) VALUES (?1, ?2, ?3, ?4)",
            -1,
            &stmt,
            nil
        ) == SQLITE_OK, let stmt else {
            throw NSError(domain: "UsageInfraTests", code: 1)
        }
        sqlite3_bind_int64(stmt, 1, idx)
        sqlite3_bind_int64(stmt, 2, stepType)
        sqlite3_bind_int64(stmt, 3, status)
        let rc: Int32 = metadata.withUnsafeBytes { raw in
            sqlite3_bind_blob(stmt, 4, raw.baseAddress, Int32(metadata.count), sqliteTransient)
            return sqlite3_step(stmt)
        }
        guard rc == SQLITE_DONE else {
            throw NSError(domain: "UsageInfraTests", code: Int(rc))
        }
    }

    private static func insertGenMetadata(
        _ db: OpaquePointer,
        idx: Int64,
        data: Data
    ) throws {
        var stmt: OpaquePointer?
        defer { _ = sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(
            db,
            "INSERT INTO gen_metadata (idx, data, size) VALUES (?1, ?2, ?3)",
            -1,
            &stmt,
            nil
        ) == SQLITE_OK, let stmt else {
            throw NSError(domain: "UsageInfraTests", code: 2)
        }
        sqlite3_bind_int64(stmt, 1, idx)
        let rc: Int32 = data.withUnsafeBytes { raw in
            sqlite3_bind_blob(stmt, 2, raw.baseAddress, Int32(data.count), sqliteTransient)
            sqlite3_bind_int64(stmt, 3, Int64(data.count))
            return sqlite3_step(stmt)
        }
        guard rc == SQLITE_DONE else {
            throw NSError(domain: "UsageInfraTests", code: Int(rc))
        }
    }

    private static func fileInodeAndMtimeNs(at url: URL) throws -> (inode: UInt64, mtimeNs: Int64, size: Int64) {
        var st = stat()
        guard lstat(url.path, &st) == 0 else {
            throw NSError(domain: "UsageInfraTests", code: Int(errno))
        }
        let mtimeNs = Int64(st.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(st.st_mtimespec.tv_nsec)
        return (UInt64(st.st_ino), mtimeNs, Int64(st.st_size))
    }

    // MARK: - 1. Path A: SQLite WAL + Protobuf Fidelity & Disk Cache Persistence

    @Test("AntigravityUsageCollector parses SQLite WAL Protobuf blobs, Proto3 zero omission, filters non-15/empty steps, and caches incrementally")
    func sqliteWALCollectionAndProtobufFidelity() async throws {
        let dir = try Self.makeTempDir("wal-proto")
        defer { try? FileManager.default.removeItem(at: dir) }

        let root = dir.appendingPathComponent("agy-root", isDirectory: true)
        let dbURL = root
            .appendingPathComponent("conversations", isDirectory: true)
            .appendingPathComponent("conv-wal.db", isDirectory: false)
        let cacheURL = dir.appendingPathComponent("cache/usage-cache.json", isDirectory: false)

        let db = try Self.openWritableDB(at: dbURL)
        defer { _ = sqlite3_close(db) }
        try Self.createAntigravitySchema(db)
        try Self.execSQL(db, "PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0;")

        // Step 1: Proto3 omitted generation_index == 0, Google vendor enum #6=24
        try Self.insertStep(
            db,
            idx: 1,
            stepType: 15,
            status: 3,
            metadata: Self.makeStepMetadataBlob(epochSeconds: 1_796_120_000, generationIndex: 0, omitZeroTag3: true)
        )
        try Self.insertGenMetadata(
            db,
            idx: 0,
            data: Self.makeGenMetadataBlob(
                canonicalModel: "gemini-4-neon",
                displayLabel: "Gemini 4 Neon (High)",
                ttftMs: 1_250,
                streamingMs: 4_500,
                inputTokens: 15_000,
                outputTokens: 1_200,
                cacheWriteTokens: 0,
                cacheReadTokens: 85_000,
                vendorEnumTag6: 24,
                thinkingTokens: 500,
                responseOutputTokens: 700,
                responseId: "resp-0"
            )
        )

        // Non-15 steps (132 tool call, 23 checkpoint) reusing generation_index=0 MUST be ignored!
        try Self.insertStep(
            db,
            idx: 2,
            stepType: 132,
            status: 3,
            metadata: Self.makeStepMetadataBlob(epochSeconds: 1_796_120_010, generationIndex: 0, omitZeroTag3: true)
        )
        try Self.insertStep(
            db,
            idx: 3,
            stepType: 23,
            status: 3,
            metadata: Self.makeStepMetadataBlob(epochSeconds: 1_796_120_020, generationIndex: 0, omitZeroTag3: true)
        )

        // Incomplete step (status != 3) MUST be ignored!
        try Self.insertStep(
            db,
            idx: 4,
            stepType: 15,
            status: 2,
            metadata: Self.makeStepMetadataBlob(epochSeconds: 1_796_120_030, generationIndex: 1)
        )

        // Empty-token step MUST be ignored!
        try Self.insertStep(
            db,
            idx: 5,
            stepType: 15,
            status: 3,
            metadata: Self.makeStepMetadataBlob(epochSeconds: 1_796_120_040, generationIndex: 2)
        )
        try Self.insertGenMetadata(
            db,
            idx: 2,
            data: Self.makeGenMetadataBlob(
                canonicalModel: "gemini-4-neon",
                inputTokens: 0,
                outputTokens: 0,
                cacheWriteTokens: 0,
                cacheReadTokens: 0,
                thinkingTokens: 0,
                responseOutputTokens: 0
            )
        )

        // Step 6: Explicit generation_index = 1, Anthropic vendor enum #6=26
        try Self.insertStep(
            db,
            idx: 6,
            stepType: 15,
            status: 3,
            metadata: Self.makeStepMetadataBlob(epochSeconds: 1_796_120_050, generationIndex: 1)
        )
        try Self.insertGenMetadata(
            db,
            idx: 1,
            data: Self.makeGenMetadataBlob(
                canonicalModel: "claude-opus-5-5-medium",
                displayLabel: "Claude Opus 5.5 (Medium)",
                ttftMs: 2_100,
                streamingMs: 6_200,
                inputTokens: 8_000,
                outputTokens: 900,
                cacheWriteTokens: 5_000,
                cacheReadTokens: 40_000,
                vendorEnumTag6: 26,
                thinkingTokens: 400,
                responseOutputTokens: 500,
                responseId: "resp-1"
            )
        )

        #expect(FileManager.default.fileExists(atPath: dbURL.path + "-wal"))

        let collector = AntigravityUsageCollector(roots: [root], cacheFileURL: cacheURL)
        let first = try await collector.collect(now: Date(timeIntervalSince1970: 1_796_126_400))

        #expect(first.scannedDatabases == 1)
        #expect(first.scannedTranscripts == 0)
        #expect(first.skippedBusyDatabases == 0)
        #expect(first.cacheHits == 0)
        #expect(first.turns.count == 2)

        let turn0 = first.turns[0]
        #expect(turn0.conversationID == "conv-wal")
        #expect(turn0.stepIndex == 1)
        #expect(turn0.rawModelID == "gemini-4-neon")
        #expect(turn0.displayLabel == "Gemini 4 Neon (High)")
        #expect(turn0.inputTokens == 15_000)
        #expect(turn0.outputTokens == 1_200)
        #expect(turn0.thinkingTokens == 500)
        #expect(turn0.cacheReadTokens == 85_000)
        #expect(turn0.cacheWriteTokens == 0)
        #expect(turn0.ttftMs == 1_250)
        #expect(turn0.streamingMs == 4_500)
        #expect(turn0.hasNativeTiming)
        #expect(turn0.source == .sqliteProtobuf)

        let turn1 = first.turns[1]
        #expect(turn1.stepIndex == 6)
        #expect(turn1.rawModelID == "claude-opus-5-5-medium")
        #expect(turn1.inputTokens == 8_000)
        #expect(turn1.outputTokens == 900)
        #expect(turn1.thinkingTokens == 400)
        #expect(turn1.cacheReadTokens == 40_000)
        #expect(turn1.cacheWriteTokens == 5_000)
        #expect(turn1.ttftMs == 2_100)
        #expect(turn1.streamingMs == 6_200)

        // Fresh collector instance hydrates from disk cache and gets a cache hit with zero rescans.
        #expect(FileManager.default.fileExists(atPath: cacheURL.path))
        let secondCollector = AntigravityUsageCollector(roots: [root], cacheFileURL: cacheURL)
        let second = try await secondCollector.collect(now: Date(timeIntervalSince1970: 1_796_126_500))
        #expect(second.scannedDatabases == 0)
        #expect(second.cacheHits == 1)
        #expect(second.turns == first.turns)
    }

    // MARK: - 2. Archived Non-WAL & Sidecar-Less WAL DB Zero-Write Guarantee (+ URI Escaping)

    @Test("Archived non-WAL and sidecar-less WAL SQLite DBs create ZERO -wal and ZERO -shm sidecars after collection (including %?# URI escaping)")
    func archivedNonWALDatabaseCreatesZeroSidecars() async throws {
        let dir = try Self.makeTempDir("archived-zero-write")
        defer { try? FileManager.default.removeItem(at: dir) }

        let root = dir.appendingPathComponent("agy-root", isDirectory: true)
        let walArchivedURL = root
            .appendingPathComponent("conversations", isDirectory: true)
            .appendingPathComponent("archived%20?conv#1.db", isDirectory: false)
        let deleteArchivedURL = root
            .appendingPathComponent("conversations", isDirectory: true)
            .appendingPathComponent("archived-delete.db", isDirectory: false)

        // DB 1: WAL-format header (bytes 18..19 == 0x02, 0x02) checkpointed cleanly with zero sidecars on disk.
        do {
            let db = try Self.openWritableDB(at: walArchivedURL)
            defer { _ = sqlite3_close(db) }
            try Self.createAntigravitySchema(db)
            try Self.execSQL(db, "PRAGMA journal_mode=WAL;")
            try Self.insertStep(
                db,
                idx: 1,
                stepType: 15,
                status: 3,
                metadata: Self.makeStepMetadataBlob(epochSeconds: 1_796_100_000, generationIndex: 0, omitZeroTag3: true)
            )
            try Self.insertGenMetadata(
                db,
                idx: 0,
                data: Self.makeGenMetadataBlob(
                    canonicalModel: "gemini-4-argon",
                    inputTokens: 4_000,
                    outputTokens: 600,
                    cacheReadTokens: 12_000
                )
            )
            try Self.execSQL(db, "PRAGMA wal_checkpoint(TRUNCATE);")
        }

        // Apple libsqlite3 may persist 0-byte sidecars after TRUNCATE; remove them after close
        // to simulate a cleanly archived sidecar-less WAL DB (header still has WAL version 2, 2).
        let walPath = walArchivedURL.path + "-wal"
        let shmPath = walArchivedURL.path + "-shm"
        if FileManager.default.fileExists(atPath: walPath) {
            try FileManager.default.removeItem(atPath: walPath)
        }
        if FileManager.default.fileExists(atPath: shmPath) {
            try FileManager.default.removeItem(atPath: shmPath)
        }
        let header = try Data(contentsOf: walArchivedURL).prefix(20)
        #expect(header.count == 20)
        #expect(header[18] == 2 && header[19] == 2)

        // DB 2: Classic non-WAL (journal_mode=DELETE) archived DB.
        do {
            let db = try Self.openWritableDB(at: deleteArchivedURL)
            defer { _ = sqlite3_close(db) }
            try Self.createAntigravitySchema(db)
            try Self.execSQL(db, "PRAGMA journal_mode=DELETE;")
            try Self.insertStep(
                db,
                idx: 1,
                stepType: 15,
                status: 3,
                metadata: Self.makeStepMetadataBlob(epochSeconds: 1_796_100_100, generationIndex: 0, omitZeroTag3: true)
            )
            try Self.insertGenMetadata(
                db,
                idx: 0,
                data: Self.makeGenMetadataBlob(
                    canonicalModel: "gemini-3.8-flash",
                    inputTokens: 1_500,
                    outputTokens: 250,
                    cacheReadTokens: 5_000
                )
            )
        }

        // Foreign DB (no steps/gen_metadata tables) should be skipped cleanly without errors.
        let foreignURL = root
            .appendingPathComponent("conversations", isDirectory: true)
            .appendingPathComponent("foreign-other.db", isDirectory: false)
        do {
            let db = try Self.openWritableDB(at: foreignURL)
            defer { _ = sqlite3_close(db) }
            try Self.execSQL(db, "CREATE TABLE kv (k TEXT PRIMARY KEY, v TEXT); INSERT INTO kv VALUES ('a', 'b');")
        }

        let deleteWalPath = deleteArchivedURL.path + "-wal"
        let deleteShmPath = deleteArchivedURL.path + "-shm"
        #expect(!FileManager.default.fileExists(atPath: walPath))
        #expect(!FileManager.default.fileExists(atPath: shmPath))
        #expect(!FileManager.default.fileExists(atPath: deleteWalPath))
        #expect(!FileManager.default.fileExists(atPath: deleteShmPath))

        let collector = AntigravityUsageCollector(roots: [root], cacheFileURL: nil)
        let result = try await collector.collect()

        #expect(result.scannedDatabases == 3)
        #expect(result.turns.count == 2)
        let byConv = Dictionary(uniqueKeysWithValues: result.turns.map { ($0.conversationID, $0) })
        let walTurn = try #require(byConv["archived%20?conv#1"])
        #expect(walTurn.inputTokens == 4_000)
        #expect(walTurn.outputTokens == 600)
        let deleteTurn = try #require(byConv["archived-delete"])
        #expect(deleteTurn.inputTokens == 1_500)
        #expect(deleteTurn.outputTokens == 250)

        // HARD HOST SAFETY ASSERTION: Zero -wal and zero -shm files created on either archived DB!
        #expect(!FileManager.default.fileExists(atPath: walPath))
        #expect(!FileManager.default.fileExists(atPath: shmPath))
        #expect(!FileManager.default.fileExists(atPath: deleteWalPath))
        #expect(!FileManager.default.fileExists(atPath: deleteShmPath))
    }

    // MARK: - 3. Composite WAL Fingerprint Invalidation

    @Test("Composite WAL fingerprint invalidates cache when -wal changes even if main .db mtime and size are unchanged")
    func compositeWALFingerprintInvalidatesOnWALWriteOnly() async throws {
        let dir = try Self.makeTempDir("wal-fingerprint")
        defer { try? FileManager.default.removeItem(at: dir) }

        let root = dir.appendingPathComponent("agy-root", isDirectory: true)
        let dbURL = root
            .appendingPathComponent("conversations", isDirectory: true)
            .appendingPathComponent("live-wal.db", isDirectory: false)
        let cacheURL = dir.appendingPathComponent("usage-cache.json", isDirectory: false)

        let db = try Self.openWritableDB(at: dbURL)
        defer { _ = sqlite3_close(db) }
        try Self.createAntigravitySchema(db)
        try Self.execSQL(db, "PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0;")

        try Self.insertStep(
            db,
            idx: 1,
            stepType: 15,
            status: 3,
            metadata: Self.makeStepMetadataBlob(epochSeconds: 1_796_120_000, generationIndex: 0, omitZeroTag3: true)
        )
        try Self.insertGenMetadata(
            db,
            idx: 0,
            data: Self.makeGenMetadataBlob(canonicalModel: "gemini-4-carbon", inputTokens: 1_000, outputTokens: 200)
        )

        let collector = AntigravityUsageCollector(roots: [root], cacheFileURL: cacheURL)
        let pass1 = try await collector.collect()
        #expect(pass1.scannedDatabases == 1)
        #expect(pass1.cacheHits == 0)
        #expect(pass1.turns.count == 1)

        // Unchanged second pass hits cache.
        let pass2 = try await collector.collect()
        #expect(pass2.scannedDatabases == 0)
        #expect(pass2.cacheHits == 1)
        #expect(pass2.turns.count == 1)

        let dbStatBefore = try Self.fileInodeAndMtimeNs(at: dbURL)

        // Write a second turn into WAL without checkpointing: main .db stays identical while -wal grows.
        try Self.insertStep(
            db,
            idx: 2,
            stepType: 15,
            status: 3,
            metadata: Self.makeStepMetadataBlob(epochSeconds: 1_796_120_100, generationIndex: 1)
        )
        try Self.insertGenMetadata(
            db,
            idx: 1,
            data: Self.makeGenMetadataBlob(canonicalModel: "gemini-4-carbon", inputTokens: 2_500, outputTokens: 450)
        )

        let dbStatAfter = try Self.fileInodeAndMtimeNs(at: dbURL)
        #expect(dbStatBefore.mtimeNs == dbStatAfter.mtimeNs)
        #expect(dbStatBefore.size == dbStatAfter.size)

        // Third pass MUST detect WAL change and re-parse!
        let pass3 = try await collector.collect()
        #expect(pass3.scannedDatabases == 1)
        #expect(pass3.cacheHits == 0)
        #expect(pass3.turns.count == 2)
        #expect(pass3.turns.map(\.stepIndex) == [1, 2])
    }

    // MARK: - 4. Busy WAL Database Skips Promptly & Preserves Prior Cache

    @Test("Busy WAL SQLite DB never falls back to immutable=1, increments skippedBusyDatabases, and preserves cached turns")
    func busyWALDatabaseSkipsAndPreservesCache() async throws {
        let dir = try Self.makeTempDir("wal-busy")
        defer { try? FileManager.default.removeItem(at: dir) }

        let root = dir.appendingPathComponent("agy-root", isDirectory: true)
        let dbURL = root
            .appendingPathComponent("conversations", isDirectory: true)
            .appendingPathComponent("busy-conv.db", isDirectory: false)

        let db = try Self.openWritableDB(at: dbURL)
        defer { _ = sqlite3_close(db) }
        try Self.createAntigravitySchema(db)
        try Self.execSQL(db, "PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0;")
        try Self.insertStep(
            db,
            idx: 1,
            stepType: 15,
            status: 3,
            metadata: Self.makeStepMetadataBlob(epochSeconds: 1_796_120_000, generationIndex: 0, omitZeroTag3: true)
        )
        try Self.insertGenMetadata(
            db,
            idx: 0,
            data: Self.makeGenMetadataBlob(canonicalModel: "gemini-4-hydrogen", inputTokens: 3_000, outputTokens: 500)
        )

        let collector = AntigravityUsageCollector(roots: [root], cacheFileURL: nil)
        let initial = try await collector.collect()
        #expect(initial.turns.count == 1)
        #expect(initial.skippedBusyDatabases == 0)

        // Acquire an EXCLUSIVE WAL lock and mutate WAL so fingerprint changes and reader hits SQLITE_BUSY.
        try Self.execSQL(db, "PRAGMA locking_mode=EXCLUSIVE; BEGIN EXCLUSIVE;")
        try Self.insertStep(
            db,
            idx: 2,
            stepType: 15,
            status: 3,
            metadata: Self.makeStepMetadataBlob(epochSeconds: 1_796_120_060, generationIndex: 1)
        )
        try Self.insertGenMetadata(
            db,
            idx: 1,
            data: Self.makeGenMetadataBlob(canonicalModel: "gemini-4-hydrogen", inputTokens: 6_000, outputTokens: 800)
        )
        try Self.execSQL(db, "COMMIT;") // Keeps EXCLUSIVE lock while locking_mode=EXCLUSIVE is active!

        let start = ContinuousClock.now
        let busyResult = try await collector.collect()
        let elapsed = start.duration(to: .now)

        // Generous upper bound absorbs 3-vCPU CI cooperative-pool contention while guarding against lock hangs.
        #expect(elapsed < .seconds(10), "Busy WAL collect took too long: \(elapsed)")
        #expect(busyResult.skippedBusyDatabases == 1)
        #expect(busyResult.turns.count == 1)
        #expect(busyResult.turns[0].stepIndex == 1)

        // Release exclusive lock and verify next collect recovers step 2 cleanly.
        try Self.execSQL(db, "PRAGMA locking_mode=NORMAL; SELECT 1 FROM steps LIMIT 1;")
        let recovered = try await collector.collect()
        #expect(recovered.skippedBusyDatabases == 0)
        #expect(recovered.turns.count == 2)
    }

    // MARK: - 5. Symlink & FIFO Rejection for `.db` and `.jsonl`

    @Test("AntigravityUsageCollector rejects symlinks and FIFOs for .db, -wal, and .jsonl without hanging")
    func symlinkAndFIFORejectionForDBAndJSONL() async throws {
        let dir = try Self.makeTempDir("symlink-safety")
        defer { try? FileManager.default.removeItem(at: dir) }

        let outside = dir.appendingPathComponent("outside", isDirectory: true)
        let root = dir.appendingPathComponent("agy-root", isDirectory: true)
        let convDir = root.appendingPathComponent("conversations", isDirectory: true)
        let symLogsDir = root.appendingPathComponent("brain/conv-sym/.system_generated/logs", isDirectory: true)
        let fifoLogsDir = root.appendingPathComponent("brain/conv-fifo/.system_generated/logs", isDirectory: true)

        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: convDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: symLogsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: fifoLogsDir, withIntermediateDirectories: true)

        // Real DB outside root
        let outsideDB = outside.appendingPathComponent("secret.db", isDirectory: false)
        do {
            let db = try Self.openWritableDB(at: outsideDB)
            defer { _ = sqlite3_close(db) }
            try Self.createAntigravitySchema(db)
            try Self.insertStep(
                db,
                idx: 1,
                stepType: 15,
                status: 3,
                metadata: Self.makeStepMetadataBlob(epochSeconds: 1_796_120_000, generationIndex: 0, omitZeroTag3: true)
            )
            try Self.insertGenMetadata(db, idx: 0, data: Self.makeGenMetadataBlob())
        }

        // Symlinked .db inside conversations/
        let symlinkDB = convDir.appendingPathComponent("symlinked.db", isDirectory: false)
        try FileManager.default.createSymbolicLink(at: symlinkDB, withDestinationURL: outsideDB)

        // Real DB inside conversations/ whose -wal sidecar is a symlink
        let poisonedDB = convDir.appendingPathComponent("poisoned-wal.db", isDirectory: false)
        do {
            let db = try Self.openWritableDB(at: poisonedDB)
            defer { _ = sqlite3_close(db) }
            try Self.createAntigravitySchema(db)
            try Self.insertStep(
                db,
                idx: 1,
                stepType: 15,
                status: 3,
                metadata: Self.makeStepMetadataBlob(epochSeconds: 1_796_120_000, generationIndex: 0, omitZeroTag3: true)
            )
            try Self.insertGenMetadata(db, idx: 0, data: Self.makeGenMetadataBlob())
        }
        let fakeWALTarget = outside.appendingPathComponent("fake-wal", isDirectory: false)
        try Data("not-a-wal".utf8).write(to: fakeWALTarget)
        try FileManager.default.createSymbolicLink(
            at: URL(fileURLWithPath: poisonedDB.path + "-wal"),
            withDestinationURL: fakeWALTarget
        )

        // Symlinked transcript_full.jsonl
        let outsideJSONL = outside.appendingPathComponent("secret.jsonl", isDirectory: false)
        let validLine = #"{"step_index":1,"type":"PLANNER_RESPONSE","status":"DONE","model":"gemini-4-neon","input_tokens":500,"output_tokens":100}"# + "\n"
        try Data(validLine.utf8).write(to: outsideJSONL)
        try FileManager.default.createSymbolicLink(
            at: symLogsDir.appendingPathComponent("transcript_full.jsonl", isDirectory: false),
            withDestinationURL: outsideJSONL
        )

        // Named pipe (FIFO) at transcript_full.jsonl — MUST NOT block or hang!
        let fifoPath = fifoLogsDir.appendingPathComponent("transcript_full.jsonl", isDirectory: false).path
        #expect(mkfifo(fifoPath, 0o600) == 0)

        let collector = AntigravityUsageCollector(roots: [root], cacheFileURL: nil)
        let result = try await collector.collect()

        #expect(result.turns.isEmpty)
        #expect(result.scannedDatabases == 0)
        #expect(result.scannedTranscripts == 0)
    }

    // MARK: - 6. Path B: 64 KiB Streaming Pre-Filter & Path A/B Dedup by TurnKey

    @Test("JSONL 64 KiB streaming pre-filter skips heavy non-matching lines and deduplicates with Path A by TurnKey")
    func jsonlStreamingPreFilterAndPathABDeduplication() async throws {
        let dir = try Self.makeTempDir("jsonl-dedup")
        defer { try? FileManager.default.removeItem(at: dir) }

        let root = dir.appendingPathComponent("agy-root", isDirectory: true)

        // Path A DB covers (conv-shared, step 1) with native timing & display label.
        let dbURL = root
            .appendingPathComponent("conversations", isDirectory: true)
            .appendingPathComponent("conv-shared.db", isDirectory: false)
        do {
            let db = try Self.openWritableDB(at: dbURL)
            defer { _ = sqlite3_close(db) }
            try Self.createAntigravitySchema(db)
            try Self.insertStep(
                db,
                idx: 1,
                stepType: 15,
                status: 3,
                metadata: Self.makeStepMetadataBlob(epochSeconds: 1_796_120_000, generationIndex: 0, omitZeroTag3: true)
            )
            try Self.insertGenMetadata(
                db,
                idx: 0,
                data: Self.makeGenMetadataBlob(
                    canonicalModel: "gemini-4-neon",
                    displayLabel: "Gemini 4 Neon (High)",
                    ttftMs: 950,
                    streamingMs: 3_100,
                    inputTokens: 10_000,
                    outputTokens: 800,
                    cacheReadTokens: 50_000
                )
            )
        }

        // Path B transcript_full.jsonl spanning >160 KiB (> 2x 64 KiB streaming chunks)
        let sharedLogsDir = root.appendingPathComponent("brain/conv-shared/.system_generated/logs", isDirectory: true)
        try FileManager.default.createDirectory(at: sharedLogsDir, withIntermediateDirectories: true)
        let fullTranscriptURL = sharedLogsDir.appendingPathComponent("transcript_full.jsonl", isDirectory: false)

        let heavyFiller = String(repeating: "x", count: 32_000)
        let lines: [String] = [
            // Heavy TOOL_CALL lines (>160 KiB total) including intentionally invalid JSON skipped by byte pre-filter
            #"{"step_index":0,"type":"TOOL_CALL","status":"DONE","content":""# + heavyFiller + #"}"#,
            #"NOT_VALID_JSON_TOOL_LINE "# + heavyFiller,
            #"{"step_index":10,"type":"COMMAND_OUTPUT","status":"DONE","content":""# + heavyFiller + #"}"#,
            #"{"step_index":11,"type":"TOOL_CALL","status":"DONE","content":""# + heavyFiller + #"}"#,
            #"{"step_index":12,"type":"TOOL_CALL","status":"DONE","content":""# + heavyFiller + #"}"#,
            // Overlapping step 1 (Path A MUST win over this Path B line!)
            #"{"step_index":1,"type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-01T10:13:20Z","model":"gemini-4-neon-xhigh","input_tokens":10000,"output_tokens":800,"cache_read_tokens":50000}"#,
            // In-progress PLANNER_RESPONSE (MUST be ignored!)
            #"{"step_index":2,"type":"PLANNER_RESPONSE","status":"RUNNING","model":"gemini-4-neon","input_tokens":500,"output_tokens":50}"#,
            // Step 3 present ONLY in JSONL (Path B fills this in, testing 6-digit microsecond ISO-8601!)
            #"{"step_index":3,"type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-01T10:15:00.123456Z","model":"claude-sonnet-4-6","input_tokens":4200,"output_tokens":350,"cache_read_tokens":18000,"cache_write_tokens":1200}"#,
            // Step 4 missing `model` -> rawModelID == "unknown"
            #"{"step_index":4,"type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-01T10:16:00Z","input_tokens":900,"output_tokens":120}"#,
            // Step 5 empty usage -> filtered out
            #"{"step_index":5,"type":"PLANNER_RESPONSE","status":"DONE","model":"gemini-4-neon","input_tokens":0,"output_tokens":0,"cache_read_tokens":0}"#
        ]
        let payload = (lines.joined(separator: "\n") + "\n").data(using: .utf8)!
        #expect(payload.count > 160_000)
        try payload.write(to: fullTranscriptURL)

        // Second conversation with ONLY fallback `transcript.jsonl` (no `transcript_full.jsonl`)
        let fallbackLogsDir = root.appendingPathComponent("brain/conv-compact/.system_generated/logs", isDirectory: true)
        try FileManager.default.createDirectory(at: fallbackLogsDir, withIntermediateDirectories: true)
        let compactURL = fallbackLogsDir.appendingPathComponent("transcript.jsonl", isDirectory: false)
        let compactLine = #"{"step_index":1,"type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-01T10:20:00Z","model":"gemini-3.8-flash-high","input_tokens":2000,"output_tokens":250,"cache_read_tokens":6000}"# + "\n"
        try Data(compactLine.utf8).write(to: compactURL)

        let cacheURL = dir.appendingPathComponent("usage-cache.json", isDirectory: false)
        let collector = AntigravityUsageCollector(roots: [root], cacheFileURL: cacheURL)
        let result = try await collector.collect()

        #expect(result.scannedDatabases == 1)
        #expect(result.scannedTranscripts == 2)
        #expect(result.turns.count == 4)

        let byKey = Dictionary(uniqueKeysWithValues: result.turns.map { ($0.turnKey, $0) })

        // Step (conv-shared, 1): Path A won over Path B!
        let step1 = try #require(byKey[TurnKey(conversationID: "conv-shared", stepIndex: 1)])
        #expect(step1.source == .sqliteProtobuf)
        #expect(step1.hasNativeTiming)
        #expect(step1.ttftMs == 950)
        #expect(step1.streamingMs == 3_100)

        // Step (conv-shared, 3): Path B filled in with explicit cache fields & fractional timestamp!
        let step3 = try #require(byKey[TurnKey(conversationID: "conv-shared", stepIndex: 3)])
        #expect(step3.source == .transcriptJSONL)
        #expect(!step3.hasNativeTiming)
        #expect(step3.hasExplicitCacheFields)
        #expect(step3.rawModelID == "claude-sonnet-4-6")
        #expect(step3.inputTokens == 4_200)
        #expect(step3.outputTokens == 350)
        #expect(step3.cacheReadTokens == 18_000)
        #expect(step3.cacheWriteTokens == 1_200)
        #expect(step3.timestamp != nil)

        // Step (conv-shared, 4): Missing model becomes "unknown"
        let step4 = try #require(byKey[TurnKey(conversationID: "conv-shared", stepIndex: 4)])
        #expect(step4.rawModelID == "unknown")
        #expect(!step4.hasExplicitCacheFields)

        // Step (conv-compact, 1): Fallback transcript.jsonl parsed cleanly
        let compactStep = try #require(byKey[TurnKey(conversationID: "conv-compact", stepIndex: 1)])
        #expect(compactStep.rawModelID == "gemini-3.8-flash-high")
        #expect(compactStep.inputTokens == 2_000)

        // Deleting compact transcript prunes its cache entry on next collect.
        try FileManager.default.removeItem(at: compactURL)
        let afterPrune = try await collector.collect()
        #expect(afterPrune.turns.count == 3)
        #expect(afterPrune.cacheHits == 2) // conv-shared.db + conv-shared transcript_full.jsonl
    }

    @Test("AntigravityUsageCollector skips forked sourceSession steps, prefers step-level tag 9 usage, inherits USER_INPUT Model Selection, and preserves contentRevision on unchanged WAL touch")
    func testForkedSkipStepUsageModelSelectionAndContentRevision() async throws {
        let dir = try Self.makeTempDir("usage-ccswitch-parity")
        defer { try? FileManager.default.removeItem(at: dir) }

        let root = dir.appendingPathComponent("antigravity", isDirectory: true)
        let convDir = root.appendingPathComponent("conversations", isDirectory: true)
        try FileManager.default.createDirectory(at: convDir, withIntermediateDirectories: true)

        let ownSessionID = "11111111-1111-1111-1111-111111111111"
        let forkedFromID = "22222222-2222-2222-2222-222222222222"
        let dbURL = convDir.appendingPathComponent("\(ownSessionID).db", isDirectory: false)

        // Build step metadata blobs with tag 9 stepUsage and tag 20 -> tag 4 sourceSession
        let ts = Self.signedVarintField(1, 1_796_200_000)
        let step1Usage = Self.signedVarintField(2, 2_805)
            + Self.signedVarintField(3, 1_811)
            + Self.signedVarintField(5, 153_000)
        let step1Meta = Data(
            Self.lengthDelimitedField(1, ts)
                + Self.lengthDelimitedField(9, step1Usage)
                + Self.lengthDelimitedField(20, Self.varintField(3, 0) + Self.stringField(4, ownSessionID))
        )
        // Step 2 replayed from another forked session — MUST be skipped!
        let step2Meta = Data(
            Self.lengthDelimitedField(1, ts)
                + Self.lengthDelimitedField(9, step1Usage)
                + Self.lengthDelimitedField(20, Self.varintField(3, 1) + Self.stringField(4, forkedFromID))
        )

        // Aggregated gen_metadata has inflated counters (99_999) — step-level tag 9 MUST win!
        let gen0 = Self.makeGenMetadataBlob(
            canonicalModel: "gemini-4-carbon",
            displayLabel: "Gemini 4 Carbon (Medium)",
            ttftMs: 8_500,
            streamingMs: 21_900,
            inputTokens: 99_999,
            outputTokens: 88_888,
            cacheReadTokens: 777_777
        )
        let gen1 = Self.makeGenMetadataBlob(
            canonicalModel: "gemini-4-carbon",
            displayLabel: "Gemini 4 Carbon (Medium)",
            ttftMs: 1_000,
            streamingMs: 2_000,
            inputTokens: 5_000,
            outputTokens: 500,
            cacheReadTokens: 10_000
        )

        do {
            let db = try Self.openWritableDB(at: dbURL)
            defer { _ = sqlite3_close(db) }
            try Self.createAntigravitySchema(db)
            try Self.insertStep(db, idx: 1, stepType: 15, status: 3, metadata: step1Meta)
            try Self.insertStep(db, idx: 2, stepType: 15, status: 3, metadata: step2Meta)
            try Self.insertGenMetadata(db, idx: 0, data: gen0)
            try Self.insertGenMetadata(db, idx: 1, data: gen1)
        }

        // Transcript testing USER_INPUT Model Selection inheritance + latest-record-wins on duplicate step_index
        let logsDir = root.appendingPathComponent("brain/conv-inherit/.system_generated/logs", isDirectory: true)
        try FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true)
        let transcriptURL = logsDir.appendingPathComponent("transcript_full.jsonl", isDirectory: false)
        let transcriptLines = [
            #"{"step_index":0,"type":"USER_INPUT","status":"DONE","content":"User changed setting `Model Selection` from Gemini 4 Argon (High) to Gemini 4 Carbon (Medium)."}"#,
            #"{"step_index":1,"type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-02T10:00:00Z","input_tokens":1000,"output_tokens":200,"cache_read_tokens":5000}"#,
            #"{"step_index":1,"type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-02T10:00:01Z","input_tokens":1500,"output_tokens":350,"cache_read_tokens":9000}"#
        ].joined(separator: "\n") + "\n"
        try Data(transcriptLines.utf8).write(to: transcriptURL)

        let cacheURL = dir.appendingPathComponent("usage-cache.json", isDirectory: false)
        let collector = AntigravityUsageCollector(roots: [root], cacheFileURL: cacheURL)
        let first = try await collector.collect()

        // Expect exactly 2 turns: step 1 of ownSessionID (step 2 skipped as forked!) + step 1 of conv-inherit
        #expect(first.turns.count == 2)
        let byKey = Dictionary(uniqueKeysWithValues: first.turns.map { ($0.turnKey, $0) })

        let ownTurn = try #require(byKey[TurnKey(conversationID: ownSessionID, stepIndex: 1)])
        #expect(ownTurn.inputTokens == 2_805)
        #expect(ownTurn.outputTokens == 1_811)
        #expect(ownTurn.cacheReadTokens == 153_000)
        #expect(byKey[TurnKey(conversationID: ownSessionID, stepIndex: 2)] == nil)

        let inheritedTurn = try #require(byKey[TurnKey(conversationID: "conv-inherit", stepIndex: 1)])
        #expect(inheritedTurn.rawModelID == "Gemini 4 Carbon (Medium)")
        #expect(inheritedTurn.inputTokens == 1_500)
        #expect(inheritedTurn.outputTokens == 350)
        #expect(inheritedTurn.cacheReadTokens == 9_000)

        // Touch the DB's mtime without changing rows — re-scan decodes identical turns so contentRevision MUST stay unchanged!
        let futureDate = Date().addingTimeInterval(10)
        try FileManager.default.setAttributes([.modificationDate: futureDate], ofItemAtPath: dbURL.path)
        let second = try await collector.collect()
        #expect(second.scannedDatabases == 1)
        #expect(second.contentRevision == first.contentRevision)
    }

    // MARK: - ModelPricingService Fixtures

    private static let sampleModelsDevJSON = Data(
        """
        {
          "anthropic": {
            "models": {
              "claude-opus-4-6": {
                "name": "Claude Opus 4.6",
                "cost": { "input": 5, "output": 25, "cache_read": 0.5, "cache_write": 6.25 },
                "limit": { "context": 1000000 }
              },
              "claude-retired-remote": {
                "name": "Claude Retired Remote",
                "cost": { "input": 7.5, "output": 37.5, "cache_read": 0.75, "cache_write": 9.375 }
              }
            }
          },
          "google": {
            "models": {
              "gemini-4-neon": {
                "name": "Gemini 4 Neon",
                "cost": { "input": 3.25, "output": 16.25, "cache_read": 0.1625 },
                "limit": { "context": 1048576 }
              }
            }
          },
          "random-third-party": {
            "models": {
              "cheap-reseller-model": {
                "name": "Should Be Skipped",
                "cost": { "input": 0.01, "output": 0.02 }
              }
            }
          }
        }
        """.utf8
    )

    private static let sampleLiteLLMJSON = Data(
        """
        {
          "claude-sonnet-4-6": {
            "litellm_provider": "anthropic",
            "max_input_tokens": 1000000,
            "input_cost_per_token": 0.000003,
            "output_cost_per_token": 0.000015,
            "cache_read_input_token_cost": 0.0000003,
            "cache_creation_input_token_cost": 0.00000375,
            "cache_creation_input_token_cost_above_1hr": 0.000006
          },
          "us.anthropic.claude-sonnet-4-6": {
            "litellm_provider": "anthropic",
            "input_cost_per_token": 0.0000033,
            "output_cost_per_token": 0.0000165
          },
          "gemini/gemini-4-neon": {
            "litellm_provider": "gemini",
            "max_input_tokens": 1048576,
            "input_cost_per_token": 0.0000035,
            "output_cost_per_token": 0.0000175,
            "cache_read_input_token_cost": 0.000000175
          }
        }
        """.utf8
    )

    private static let implausibleMissingGoogleModelsDevJSON = Data(
        """
        {
          "anthropic": {
            "models": {
              "claude-opus-4-6": {
                "name": "Claude Opus 4.6",
                "cost": { "input": 5, "output": 25 }
              }
            }
          }
        }
        """.utf8
    )

    private static let implausibleMissingGoogleLiteLLMJSON = Data(
        """
        {
          "claude-sonnet-4-6": {
            "litellm_provider": "anthropic",
            "input_cost_per_token": 0.000003,
            "output_cost_per_token": 0.000015
          }
        }
        """.utf8
    )

    private final class RecordedRequests: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [(request: URLRequest, proxy: ProxyConfig?, maxBytes: Int64)] = []

        func record(request: URLRequest, proxy: ProxyConfig?, maxBytes: Int64) {
            lock.lock()
            items.append((request, proxy, maxBytes))
            lock.unlock()
        }

        func snapshot() -> [(request: URLRequest, proxy: ProxyConfig?, maxBytes: Int64)] {
            lock.lock()
            defer { lock.unlock() }
            return items
        }
    }

    // MARK: - 7. ModelPricingService: models.dev Success, Compact Cache & Bundled Floor

    @Test("ModelPricingService fetches models.dev via proxy, persists compact JSON (<40KB), merges bundled floor, and hydrates across launches")
    func pricingServiceModelsDevSuccessAndPersistence() async throws {
        let dir = try Self.makeTempDir("pricing-modelsdev")
        defer { try? FileManager.default.removeItem(at: dir) }

        let recorder = RecordedRequests()
        let t0 = Date(timeIntervalSince1970: 1_796_126_400)
        let proxy = ProxyConfig(host: "127.0.0.1", mixedPort: 2081)

        let service = ModelPricingService(
            cacheDirectory: dir,
            ttl: 24 * 60 * 60,
            transport: { request, proxyConfig, maxBytes in
                recorder.record(request: request, proxy: proxyConfig, maxBytes: maxBytes)
                #expect(request.url == ModelPricingService.defaultPrimaryURL)
                return HTTPByteResponse(statusCode: 200, etag: "\"md-etag-v1\"", data: Self.sampleModelsDevJSON)
            }
        )

        // Before refresh: bundled-only floor is active and stale.
        let before = await service.loadCachedState(now: t0)
        #expect(before.source == nil)
        #expect(before.isStale)
        #expect(before.lastRefreshedAt == nil)
        #expect(before.catalog.resolvePricing(for: "claude-sonnet-4-5") != nil)

        let outcome = try await service.refreshRemote(policy: .useProxy(proxy), now: t0)
        #expect(outcome.source == .modelsDev)
        #expect(!outcome.wasNotModified)
        #expect(outcome.refreshedAt == t0)
        #expect(
            outcome.tierReport == PricingTierAttemptReport(
                modelsDev: .active,
                liteLLM: .standby,
                bundledSnapshot: .standby,
                retainedStaleRemoteCache: false
            )
        )

        let recorded = recorder.snapshot()
        #expect(recorded.count == 1)
        #expect(recorded[0].proxy == proxy)
        #expect(recorded[0].request.value(forHTTPHeaderField: "If-None-Match") == nil)

        // Remote price overrides bundled rate for gemini-4-neon (3.25 vs bundled 3.0).
        let neon = try #require(outcome.catalog.resolvePricing(for: "gemini-4-neon"))
        #expect(neon.baseRates.inputPerMillion == Decimal(string: "3.25", locale: Locale(identifier: "en_US_POSIX")))
        #expect(neon.provenance == .priced(.modelsDev))

        // Bundled-only model (omitted by models.dev) remains available via bundled floor!
        let sonnet45 = try #require(outcome.catalog.resolvePricing(for: "claude-sonnet-4-5"))
        #expect(sonnet45.provenance == .priced(.bundled))

        // Verify compact disk artifact (< 40 KB) and metadata file.
        let catalogURL = ModelPricingService.catalogFileURL(in: dir)
        let metaURL = ModelPricingService.metadataFileURL(in: dir)
        let catalogData = try Data(contentsOf: catalogURL)
        #expect(catalogData.count > 0 && catalogData.count < 40 * 1024)
        #expect(FileManager.default.fileExists(atPath: metaURL.path))

        // Brand-new service instance hydrates from disk cleanly.
        let reloaded = ModelPricingService(cacheDirectory: dir, ttl: 24 * 60 * 60)
        let fresh = await reloaded.loadCachedState(now: t0.addingTimeInterval(3_600))
        #expect(fresh.source == .modelsDev)
        #expect(!fresh.isStale)
        #expect(fresh.lastRefreshedAt == t0)
        #expect(fresh.catalog.resolvePricing(for: "gemini-4-neon")?.baseRates.inputPerMillion == Decimal(string: "3.25", locale: Locale(identifier: "en_US_POSIX")))
        #expect(fresh.catalog.resolvePricing(for: "claude-sonnet-4-5") != nil)

        let expired = await reloaded.loadCachedState(now: t0.addingTimeInterval(25 * 3_600))
        #expect(expired.isStale)
    }

    // MARK: - 8. ModelPricingService: 304 Not Modified Preserves Catalog File Untouched

    @Test("ModelPricingService 304 Not Modified updates ONLY pricing-meta.json without rewriting pricing-catalog.json")
    func pricingServiceNotModifiedPreservesCatalogFile() async throws {
        let dir = try Self.makeTempDir("pricing-304")
        defer { try? FileManager.default.removeItem(at: dir) }

        let t0 = Date(timeIntervalSince1970: 1_796_126_400)
        let t1 = t0.addingTimeInterval(25 * 3_600)
        let recorder = RecordedRequests()

        final class PhaseBox: @unchecked Sendable {
            private let lock = NSLock()
            var return304 = false
            func set304(_ flag: Bool) { lock.lock(); return304 = flag; lock.unlock() }
            func is304() -> Bool { lock.lock(); defer { lock.unlock() }; return return304 }
        }
        let phase = PhaseBox()

        let service = ModelPricingService(
            cacheDirectory: dir,
            ttl: 24 * 60 * 60,
            transport: { request, proxy, maxBytes in
                recorder.record(request: request, proxy: proxy, maxBytes: maxBytes)
                if phase.is304() {
                    return HTTPByteResponse(statusCode: 304, etag: "\"etag-v1\"", data: Data())
                }
                return HTTPByteResponse(statusCode: 200, etag: "\"etag-v1\"", data: Self.sampleModelsDevJSON)
            }
        )

        _ = try await service.refreshRemote(policy: .direct, now: t0)

        let catalogURL = ModelPricingService.catalogFileURL(in: dir)
        let catalogBefore = try Self.fileInodeAndMtimeNs(at: catalogURL)

        phase.set304(true)
        let notModified = try await service.refreshRemote(policy: .direct, now: t1)
        #expect(notModified.wasNotModified)
        #expect(notModified.source == .modelsDev)
        #expect(notModified.refreshedAt == t1)
        #expect(notModified.catalog.resolvePricing(for: "gemini-4-neon")?.baseRates.inputPerMillion == Decimal(string: "3.25", locale: Locale(identifier: "en_US_POSIX")))

        let recorded = recorder.snapshot()
        #expect(recorded.count == 2)
        #expect(recorded[1].request.value(forHTTPHeaderField: "If-None-Match") == "\"etag-v1\"")

        // CRITICAL: `pricing-catalog.json` inode & mtime MUST be completely untouched!
        let catalogAfter = try Self.fileInodeAndMtimeNs(at: catalogURL)
        #expect(catalogAfter.inode == catalogBefore.inode)
        #expect(catalogAfter.mtimeNs == catalogBefore.mtimeNs)

        // Fresh instance sees updated refresh timestamp from `pricing-meta.json`.
        let reloaded = ModelPricingService(cacheDirectory: dir, ttl: 24 * 60 * 60)
        let loaded = await reloaded.loadCachedState(now: t1.addingTimeInterval(60))
        #expect(!loaded.isStale)
        #expect(loaded.lastRefreshedAt == t1)
    }

    // MARK: - 9. ModelPricingService: Primary Failure -> LiteLLM Fallback + Separate Per-URL ETags

    @Test("ModelPricingService falls back to LiteLLM on primary failure with strictly isolated per-URL ETags and preserves prior remote models")
    func pricingServicePrimaryFailureFallsBackToLiteLLMWithIsolatedETags() async throws {
        let dir = try Self.makeTempDir("pricing-fallback")
        defer { try? FileManager.default.removeItem(at: dir) }

        let t0 = Date(timeIntervalSince1970: 1_796_126_400)
        let t1 = t0.addingTimeInterval(3_600)
        let t2 = t1.addingTimeInterval(3_600)

        final class StubRouter: @unchecked Sendable {
            private let lock = NSLock()
            var primaryShouldFail = false
            var fallbackReturns304 = false
            var seenIfNoneMatch: [(url: String, etag: String?)] = []

            func record(url: String, etag: String?) {
                lock.lock()
                seenIfNoneMatch.append((url, etag))
                lock.unlock()
            }

            func state() -> (primaryFail: Bool, fallback304: Bool) {
                lock.lock()
                defer { lock.unlock() }
                return (primaryShouldFail, fallbackReturns304)
            }

            func update(primaryFail: Bool, fallback304: Bool) {
                lock.lock()
                primaryShouldFail = primaryFail
                fallbackReturns304 = fallback304
                lock.unlock()
            }

            func headers() -> [(url: String, etag: String?)] {
                lock.lock()
                defer { lock.unlock() }
                return seenIfNoneMatch
            }
        }

        let router = StubRouter()
        let service = ModelPricingService(
            cacheDirectory: dir,
            transport: { request, _, _ in
                let urlStr = request.url?.absoluteString ?? ""
                router.record(url: urlStr, etag: request.value(forHTTPHeaderField: "If-None-Match"))
                let flags = router.state()

                if request.url == ModelPricingService.defaultPrimaryURL {
                    if flags.primaryFail {
                        return HTTPByteResponse(statusCode: 503, etag: nil, data: Data())
                    }
                    return HTTPByteResponse(statusCode: 200, etag: "\"models-dev-etag\"", data: Self.sampleModelsDevJSON)
                }

                if request.url == ModelPricingService.defaultFallbackURL {
                    if flags.fallback304 {
                        return HTTPByteResponse(statusCode: 304, etag: "\"litellm-etag-1\"", data: Data())
                    }
                    return HTTPByteResponse(statusCode: 200, etag: "\"litellm-etag-1\"", data: Self.sampleLiteLLMJSON)
                }

                throw HTTPClientError.networkFailed("Unexpected URL \(urlStr)")
            }
        )

        // Pass 1: models.dev succeeds (stores `models-dev-etag` and `claude-retired-remote`).
        let first = try await service.refreshRemote(policy: .direct, now: t0)
        #expect(first.source == .modelsDev)
        #expect(first.catalog.resolvePricing(for: "claude-retired-remote") != nil)

        // Pass 2: primary returns 503 -> automatically falls back to LiteLLM WITHOUT leaking models.dev ETag!
        router.update(primaryFail: true, fallback304: false)
        let second = try await service.refreshRemote(policy: .direct, now: t1)
        #expect(second.source == .liteLLM)
        #expect(!second.wasNotModified)
        #expect(
            second.tierReport == PricingTierAttemptReport(
                modelsDev: .failed(.httpError),
                liteLLM: .active,
                bundledSnapshot: .standby,
                retainedStaleRemoteCache: false
            )
        )
        // LiteLLM rate for gemini-4-neon is active (3.5), while retired remote model from models.dev survived!
        #expect(second.catalog.resolvePricing(for: "gemini-4-neon")?.baseRates.inputPerMillion == Decimal(string: "3.5", locale: Locale(identifier: "en_US_POSIX")))
        #expect(second.catalog.resolvePricing(for: "claude-retired-remote") != nil)

        let persisted = try #require(await service.persistedStateSnapshot())
        #expect(persisted.etagsByURL[ModelPricingService.defaultPrimaryURL.absoluteString] == "\"models-dev-etag\"")
        #expect(persisted.etagsByURL[ModelPricingService.defaultFallbackURL.absoluteString] == "\"litellm-etag-1\"")

        // Pass 3: primary still 503, fallback receives ITS OWN `litellm-etag-1` and returns 304!
        router.update(primaryFail: true, fallback304: true)
        let third = try await service.refreshRemote(policy: .direct, now: t2)
        #expect(third.source == .liteLLM)
        #expect(third.wasNotModified)

        let seen = router.headers()
        // Pass 2 fallback call (index 2) MUST have nil If-None-Match (never models.dev's ETag).
        #expect(seen[2].url == ModelPricingService.defaultFallbackURL.absoluteString)
        #expect(seen[2].etag == nil)
        // Pass 3 primary call (index 3) MUST omit models.dev's stale ETag because active catalog is from LiteLLM!
        // Pass 3 fallback call (index 4) sends LiteLLM's own ETag and accepts 304 cleanly.
        #expect(seen[3].url == ModelPricingService.defaultPrimaryURL.absoluteString)
        #expect(seen[3].etag == nil)
        #expect(seen[4].url == ModelPricingService.defaultFallbackURL.absoluteString)
        #expect(seen[4].etag == "\"litellm-etag-1\"")
    }

    // MARK: - 10. ModelPricingService: Implausible Catalog Rejected Without Downgrading Cache

    @Test("ModelPricingService rejects implausible catalogs without downgrading previous verified remote cache or ETags")
    func pricingServiceRejectsImplausibleCatalogWithoutDowngrade() async throws {
        let dir = try Self.makeTempDir("pricing-implausible")
        defer { try? FileManager.default.removeItem(at: dir) }

        let t0 = Date(timeIntervalSince1970: 1_796_126_400)
        let t1 = t0.addingTimeInterval(7_200)

        final class ModeBox: @unchecked Sendable {
            private let lock = NSLock()
            var serveImplausible = false
            func setImplausible(_ value: Bool) { lock.lock(); serveImplausible = value; lock.unlock() }
            func isImplausible() -> Bool { lock.lock(); defer { lock.unlock() }; return serveImplausible }
        }
        let mode = ModeBox()

        let service = ModelPricingService(
            cacheDirectory: dir,
            transport: { request, _, _ in
                if !mode.isImplausible() {
                    return HTTPByteResponse(statusCode: 200, etag: "\"good-etag\"", data: Self.sampleModelsDevJSON)
                }
                if request.url == ModelPricingService.defaultPrimaryURL {
                    return HTTPByteResponse(
                        statusCode: 200,
                        etag: "\"bad-primary-etag\"",
                        data: Self.implausibleMissingGoogleModelsDevJSON
                    )
                }
                return HTTPByteResponse(
                    statusCode: 200,
                    etag: "\"bad-fallback-etag\"",
                    data: Self.implausibleMissingGoogleLiteLLMJSON
                )
            }
        )

        _ = try await service.refreshRemote(policy: .direct, now: t0)
        mode.setImplausible(true)

        do {
            _ = try await service.refreshRemote(policy: .direct, now: t1)
            Issue.record("Expected implausible catalog refresh to throw")
        } catch let error as PricingRefreshError {
            #expect(error.reason == .implausibleCatalog(source: .liteLLM))
            #expect(error.primaryReason == .implausibleCatalog(source: .modelsDev))
            #expect(error.failureKind == .implausibleCatalog)
            #expect(error.primaryFailureKind == .implausibleCatalog)
            #expect(
                error.tierReport == PricingTierAttemptReport(
                    modelsDev: .failed(.implausibleCatalog),
                    liteLLM: .failed(.implausibleCatalog),
                    bundledSnapshot: .standby,
                    retainedStaleRemoteCache: true
                )
            )
        }

        // Previous verified remote cache & ETag MUST remain intact in memory AND on disk!
        let snapshot = try #require(await service.persistedStateSnapshot())
        #expect(snapshot.lastSource == .modelsDev)
        #expect(snapshot.lastSuccessfulRefreshAt == t0)
        #expect(snapshot.etagsByURL[ModelPricingService.defaultPrimaryURL.absoluteString] == "\"good-etag\"")
        #expect(snapshot.etagsByURL[ModelPricingService.defaultFallbackURL.absoluteString] == nil)

        let reloaded = ModelPricingService(cacheDirectory: dir)
        let loaded = await reloaded.loadCachedState(now: t0.addingTimeInterval(60))
        #expect(loaded.source == .modelsDev)
        #expect(loaded.catalog.resolvePricing(for: "claude-retired-remote") != nil)
    }

    // MARK: - 11. ModelPricingService: Fail-Closed Proxy Block & Response Too Large Mapping

    @Test("ModelPricingService blockedFailClosed issues zero network requests and maps HTTPClientError.responseTooLarge cleanly")
    func pricingServiceFailClosedBlocksAllNetworkCalls() async throws {
        let recorder = RecordedRequests()
        let service = ModelPricingService(
            cacheDirectory: nil,
            transport: { request, proxy, maxBytes in
                recorder.record(request: request, proxy: proxy, maxBytes: maxBytes)
                throw HTTPClientError.responseTooLarge(limit: maxBytes)
            }
        )

        do {
            _ = try await service.refreshRemote(policy: .blockedFailClosed)
            Issue.record("Expected blockedFailClosed error")
        } catch let error as PricingRefreshError {
            #expect(error == .blockedFailClosed)
            #expect(error.failureKind == .proxyBlockedFailClosed)
        }
        #expect(recorder.snapshot().isEmpty)

        // Direct policy hits transport and maps responseTooLarge cleanly to PricingRefreshFailureKind.responseTooLarge.
        do {
            _ = try await service.refreshRemote(policy: .direct)
            Issue.record("Expected responseTooLarge error")
        } catch let error as PricingRefreshError {
            let expectedLimit = ModelPricingService.defaultMaxResponseBytes
            #expect(error.reason == .responseTooLarge(limit: expectedLimit))
            #expect(error.primaryReason == .responseTooLarge(limit: expectedLimit))
            #expect(error.failureKind == .responseTooLarge)
            #expect(
                error.tierReport == PricingTierAttemptReport(
                    modelsDev: .failed(.responseTooLarge),
                    liteLLM: .failed(.responseTooLarge),
                    bundledSnapshot: .active,
                    retainedStaleRemoteCache: false
                )
            )
        }
        #expect(recorder.snapshot().count == 2) // Primary + Fallback attempted
    }

    // MARK: - 12. Regression [Carbon HIGH-1]: Recovering from LiteLLM to models.dev Omits Stale ETag & Restores Rates

    @Test("Regression [Carbon HIGH-1]: recovering from LiteLLM back to models.dev omits stale ETag, rejects cross-source 304, and restores models.dev rates")
    func pricingServiceRecoveryFromLiteLLMOmitsStaleETagAndRestoresPrimaryRates() async throws {
        let dir = try Self.makeTempDir("pricing-recovery-etag")
        defer { try? FileManager.default.removeItem(at: dir) }

        let t0 = Date(timeIntervalSince1970: 1_796_126_400)
        let t1 = t0.addingTimeInterval(3_600)
        let t2 = t1.addingTimeInterval(3_600)
        let t3 = t2.addingTimeInterval(3_600)
        let t4 = t3.addingTimeInterval(3_600)

        enum PrimaryBehavior: Sendable {
            case ok200
            case fail503
            case spurious304
            case ok304
        }

        final class RecoveryRouter: @unchecked Sendable {
            private let lock = NSLock()
            var primaryBehavior: PrimaryBehavior = .ok200
            var requests: [(url: String, ifNoneMatch: String?)] = []

            func setPrimary(_ behavior: PrimaryBehavior) {
                lock.lock()
                primaryBehavior = behavior
                lock.unlock()
            }

            func recordAndBehavior(url: String, etag: String?) -> PrimaryBehavior {
                lock.lock()
                defer { lock.unlock() }
                requests.append((url, etag))
                return primaryBehavior
            }

            func recorded() -> [(url: String, ifNoneMatch: String?)] {
                lock.lock()
                defer { lock.unlock() }
                return requests
            }
        }

        let router = RecoveryRouter()
        let service = ModelPricingService(
            cacheDirectory: dir,
            transport: { request, _, _ in
                let urlStr = request.url?.absoluteString ?? ""
                let etag = request.value(forHTTPHeaderField: "If-None-Match")
                let mode = router.recordAndBehavior(url: urlStr, etag: etag)

                if request.url == ModelPricingService.defaultPrimaryURL {
                    switch mode {
                    case .ok200:
                        return HTTPByteResponse(statusCode: 200, etag: "\"md-etag-1\"", data: Self.sampleModelsDevJSON)
                    case .fail503:
                        return HTTPByteResponse(statusCode: 503, etag: nil, data: Data())
                    case .spurious304, .ok304:
                        return HTTPByteResponse(statusCode: 304, etag: "\"md-etag-1\"", data: Data())
                    }
                }
                if request.url == ModelPricingService.defaultFallbackURL {
                    return HTTPByteResponse(statusCode: 200, etag: "\"ll-etag-1\"", data: Self.sampleLiteLLMJSON)
                }
                throw HTTPClientError.networkFailed("Unexpected URL \(urlStr)")
            }
        )

        let rate325 = Decimal(string: "3.25", locale: Locale(identifier: "en_US_POSIX"))!
        let rate350 = Decimal(string: "3.5", locale: Locale(identifier: "en_US_POSIX"))!

        // Step 1: models.dev 200 OK ($3.25)
        let r1 = try await service.refreshRemote(policy: .direct, now: t0)
        #expect(r1.source == .modelsDev)
        #expect(r1.catalog.resolvePricing(for: "gemini-4-neon")?.baseRates.inputPerMillion == rate325)

        // Step 2: models.dev fails (503) -> LiteLLM 200 OK ($3.50)
        router.setPrimary(.fail503)
        let r2 = try await service.refreshRemote(policy: .direct, now: t1)
        #expect(r2.source == .liteLLM)
        #expect(r2.catalog.resolvePricing(for: "gemini-4-neon")?.baseRates.inputPerMillion == rate350)

        // Step 3: Spurious 304 from models.dev while active catalog is LiteLLM MUST be rejected (falls back to LiteLLM)
        router.setPrimary(.spurious304)
        let r3 = try await service.refreshRemote(policy: .direct, now: t2)
        #expect(r3.source == .liteLLM)

        // Step 4: models.dev recovers with 200 OK -> MUST NOT send stale ETag and MUST restore $3.25!
        router.setPrimary(.ok200)
        let r4 = try await service.refreshRemote(policy: .direct, now: t3)
        #expect(r4.source == .modelsDev)
        #expect(!r4.wasNotModified)
        #expect(r4.catalog.resolvePricing(for: "gemini-4-neon")?.baseRates.inputPerMillion == rate325)

        // Step 5: Now that lastSource == .modelsDev, subsequent refresh sends ETag and accepts 304 cleanly!
        router.setPrimary(.ok304)
        let r5 = try await service.refreshRemote(policy: .direct, now: t4)
        #expect(r5.source == .modelsDev)
        #expect(r5.wasNotModified)
        #expect(r5.catalog.resolvePricing(for: "gemini-4-neon")?.baseRates.inputPerMillion == rate325)

        let reqs = router.recorded()
        // reqs[0] = Step 1 primary (nil), reqs[1] = Step 2 primary ("md-etag-1"), reqs[2] = Step 2 fallback (nil),
        // reqs[3] = Step 3 primary (nil!), reqs[4] = Step 3 fallback ("ll-etag-1"),
        // reqs[5] = Step 4 primary (nil!), reqs[6] = Step 5 primary ("md-etag-1").
        #expect(reqs.count == 7)
        #expect(reqs[3].url == ModelPricingService.defaultPrimaryURL.absoluteString)
        #expect(reqs[3].ifNoneMatch == nil)
        #expect(reqs[5].url == ModelPricingService.defaultPrimaryURL.absoluteString)
        #expect(reqs[5].ifNoneMatch == nil)
        #expect(reqs[6].url == ModelPricingService.defaultPrimaryURL.absoluteString)
        #expect(reqs[6].ifNoneMatch == "\"md-etag-1\"")
    }

    // MARK: - 13. Regression [Argon MEDIUM-1 + Carbon MEDIUM-2]: Subdirectory Permission Denied & Cache Persistence Resilience

    @Test(
        "Regression [Argon MEDIUM-1]: subdirectory EACCES throws permissionDenied even when lstat(root) succeeds and preserves cached history",
        .enabled(if: geteuid() != 0, "POSIX chmod(0000) EACCES checks require a non-root effective UID")
    )
    func subdirectoryPermissionDeniedThrowsAndSkipsCachePruning() async throws {
        let dir = try Self.makeTempDir("perm-denied")
        let root = dir.appendingPathComponent("agy-root", isDirectory: true)
        let convDir = root.appendingPathComponent("conversations", isDirectory: true)
        let brainDir = root.appendingPathComponent("brain", isDirectory: true)
        let logsDir = brainDir.appendingPathComponent("conv-brain/.system_generated/logs", isDirectory: true)
        let cacheURL = dir.appendingPathComponent("usage-cache.json", isDirectory: false)

        defer {
            _ = chmod(convDir.path, 0o755)
            _ = chmod(brainDir.path, 0o755)
            _ = chmod(root.path, 0o755)
            try? FileManager.default.removeItem(at: dir)
        }

        try FileManager.default.createDirectory(at: convDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true)

        let dbURL = convDir.appendingPathComponent("conv-db.db", isDirectory: false)
        do {
            let db = try Self.openWritableDB(at: dbURL)
            defer { _ = sqlite3_close(db) }
            try Self.createAntigravitySchema(db)
            try Self.insertStep(
                db,
                idx: 1,
                stepType: 15,
                status: 3,
                metadata: Self.makeStepMetadataBlob(epochSeconds: 1_796_120_000, generationIndex: 0, omitZeroTag3: true)
            )
            try Self.insertGenMetadata(
                db,
                idx: 0,
                data: Self.makeGenMetadataBlob(canonicalModel: "gemini-4-neon", inputTokens: 1_000, outputTokens: 200)
            )
        }

        let transcriptURL = logsDir.appendingPathComponent("transcript_full.jsonl", isDirectory: false)
        let line = #"{"step_index":1,"type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-01T10:20:00Z","model":"claude-sonnet-4-6","input_tokens":2000,"output_tokens":300}"# + "\n"
        try Data(line.utf8).write(to: transcriptURL)

        let collector = AntigravityUsageCollector(roots: [root], cacheFileURL: cacheURL)
        let initial = try await collector.collect()
        #expect(initial.turns.count == 2)

        // Partial EACCES: lock ONLY brain/ (0000) while conversations/ stays readable.
        // Collector must succeed on conversations/ AND skip cache pruning so brain/ cache survives!
        #expect(chmod(brainDir.path, 0o000) == 0)
        let partial = try await collector.collect()
        #expect(partial.turns.count == 1)

        // Restore brain/ and verify its cached entry was NOT pruned (cacheHit == 2, zero rescans)!
        #expect(chmod(brainDir.path, 0o755) == 0)
        let afterRestore = try await collector.collect()
        #expect(afterRestore.turns.count == 2)
        #expect(afterRestore.scannedDatabases == 0)
        #expect(afterRestore.scannedTranscripts == 0)
        #expect(afterRestore.cacheHits == 2)

        // Total subdirectory EACCES: lock BOTH conversations/ and brain/ (while lstat(root) still succeeds!).
        // Collector MUST throw .permissionDenied even though root itself is lstat-able!
        #expect(chmod(convDir.path, 0o000) == 0)
        #expect(chmod(brainDir.path, 0o000) == 0)
        do {
            _ = try await collector.collect()
            Issue.record("Expected AntigravityUsageCollectorError.permissionDenied when all subdirectories are unreadable")
        } catch let error as AntigravityUsageCollectorError {
            guard case .permissionDenied = error else {
                Issue.record("Expected .permissionDenied, got \(error)")
                return
            }
            #expect(error.scanErrorKind == .permissionDenied)
        }

        // Restore permissions and confirm cached history is STILL intact!
        #expect(chmod(convDir.path, 0o755) == 0)
        #expect(chmod(brainDir.path, 0o755) == 0)
        let freshCollector = AntigravityUsageCollector(roots: [root], cacheFileURL: cacheURL)
        let afterFullRestore = try await freshCollector.collect()
        #expect(afterFullRestore.turns.count == 2)
        #expect(afterFullRestore.cacheHits == 2)
    }

    @Test("Regression [Carbon MEDIUM-2]: persistCache I/O failure preserves in-memory collection while symlink tampering still throws")
    func persistCacheIOFailurePreservesResultWhileSymlinkStillThrows() async throws {
        let dir = try Self.makeTempDir("cache-io-resilience")
        let root = dir.appendingPathComponent("agy-root", isDirectory: true)
        let logsDir = root.appendingPathComponent("brain/conv-resilient/.system_generated/logs", isDirectory: true)
        let readOnlyCacheDir = dir.appendingPathComponent("readonly-cache", isDirectory: true)
        let readOnlyCacheURL = readOnlyCacheDir.appendingPathComponent("usage-cache.json", isDirectory: false)

        defer {
            _ = chmod(readOnlyCacheDir.path, 0o755)
            try? FileManager.default.removeItem(at: dir)
        }

        try FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: readOnlyCacheDir, withIntermediateDirectories: true)

        let transcriptURL = logsDir.appendingPathComponent("transcript_full.jsonl", isDirectory: false)
        let line = #"{"step_index":1,"type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-01T10:20:00Z","model":"gemini-4-neon","input_tokens":5000,"output_tokens":400}"# + "\n"
        try Data(line.utf8).write(to: transcriptURL)

        // 1. Ordinary write failure: collect() MUST NOT discard in-memory result!
        //    Under non-root UID, test read-only directory (chmod 0555 -> EACCES).
        //    Under root UID (geteuid() == 0), root bypasses 0555, so test ENOTDIR (parent is a regular file).
        let unwritableCacheURL: URL
        if geteuid() != 0 {
            #expect(chmod(readOnlyCacheDir.path, 0o555) == 0)
            unwritableCacheURL = readOnlyCacheURL
        } else {
            let blockingFile = dir.appendingPathComponent("not-a-directory", isDirectory: false)
            try Data("file".utf8).write(to: blockingFile)
            unwritableCacheURL = blockingFile.appendingPathComponent("usage-cache.json", isDirectory: false)
        }
        let resilientCollector = AntigravityUsageCollector(roots: [root], cacheFileURL: unwritableCacheURL)
        let collected = try await resilientCollector.collect()
        #expect(collected.turns.count == 1)
        #expect(collected.turns[0].inputTokens == 5_000)
        #expect(!FileManager.default.fileExists(atPath: unwritableCacheURL.path))

        // 2. Symlink tampering on usage-cache.json MUST STILL throw storageCorrupted!
        let symlinkCacheDir = dir.appendingPathComponent("symlink-cache", isDirectory: true)
        try FileManager.default.createDirectory(at: symlinkCacheDir, withIntermediateDirectories: true)
        let decoyTarget = dir.appendingPathComponent("decoy.json", isDirectory: false)
        try Data("{}".utf8).write(to: decoyTarget)
        let symlinkCacheURL = symlinkCacheDir.appendingPathComponent("usage-cache.json", isDirectory: false)
        try FileManager.default.createSymbolicLink(at: symlinkCacheURL, withDestinationURL: decoyTarget)

        let tamperedCollector = AntigravityUsageCollector(roots: [root], cacheFileURL: symlinkCacheURL)
        do {
            _ = try await tamperedCollector.collect()
            Issue.record("Expected symlink tampering on usage-cache.json to throw storageCorrupted")
        } catch let error as AntigravityUsageCollectorError {
            guard case .storageCorrupted = error else {
                Issue.record("Expected .storageCorrupted for symlinked cache file, got \(error)")
                return
            }
        }
    }

    @Test("AntigravityUsageCollector reuses contentRevision on 100% cache hit and advances on mutation or cache reset")
    func collectorContentRevisionStableOnCacheHitAndAdvancesOnChange() async throws {
        let dir = try Self.makeTempDir("content-revision")
        let root = dir.appendingPathComponent("agy-root", isDirectory: true)
        let logsDir = root.appendingPathComponent("brain/conv-rev/.system_generated/logs", isDirectory: true)
        let cacheURL = dir.appendingPathComponent("usage-cache.json", isDirectory: false)
        defer { try? FileManager.default.removeItem(at: dir) }

        try FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true)
        let transcriptURL = logsDir.appendingPathComponent("transcript_full.jsonl", isDirectory: false)
        let line1 = #"{"step_index":1,"type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-01T10:00:00Z","model":"gemini-4-neon","input_tokens":1000,"output_tokens":200}"# + "\n"
        try Data(line1.utf8).write(to: transcriptURL)

        let collector = AntigravityUsageCollector(roots: [root], cacheFileURL: cacheURL)
        let first = try await collector.collect()
        #expect(first.turns.count == 1)
        #expect(first.scannedTranscripts == 1)
        let rev1 = try #require(first.contentRevision)

        // Second collect: 100% cache hit -> identical contentRevision & turns
        let second = try await collector.collect()
        #expect(second.scannedTranscripts == 0)
        #expect(second.cacheHits == 1)
        #expect(second.contentRevision == rev1)
        #expect(second.turns == first.turns)

        // Reset in-memory cache -> re-hydrates and bumps contentRevision cleanly
        await collector.resetInMemoryCache()
        let third = try await collector.collect()
        #expect(third.turns == first.turns)
        let rev3 = try #require(third.contentRevision)
        #expect(rev3 != rev1)

        // Append a second turn -> contentRevision advances again
        let line2 = #"{"step_index":2,"type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-01T10:05:00Z","model":"claude-opus-4-6","input_tokens":2000,"output_tokens":300}"# + "\n"
        try Data((line1 + line2).utf8).write(to: transcriptURL)
        let fourth = try await collector.collect()
        #expect(fourth.turns.count == 2)
        #expect(fourth.scannedTranscripts == 1)
        let rev4 = try #require(fourth.contentRevision)
        #expect(rev4 != rev3)
    }

    @Test("ModelPricingService refreshGeneration prevents out-of-order older refresh from overwriting newer memory and disk cache")
    func pricingServiceOutOfOrderRefreshDoesNotOverwriteNewerCache() async throws {
        let dir = try Self.makeTempDir("pricing-gen")
        defer { try? FileManager.default.removeItem(at: dir) }

        let oldJSON = Data("""
        {
          "google": {
            "models": {
              "gemini-4-neon": { "cost": { "input": 1.11, "output": 10.0, "cache_read": 0.2 } },
              "gemini-2.5-flash": { "cost": { "input": 0.3, "output": 2.5, "cache_read": 0.075 } }
            }
          },
          "anthropic": {
            "models": {
              "claude-sonnet-4-5": { "cost": { "input": 3.0, "output": 15.0, "cache_read": 0.3, "cache_write": 3.75 } },
              "claude-opus-4-1": { "cost": { "input": 15.0, "output": 75.0, "cache_read": 1.5, "cache_write": 18.75 } }
            }
          },
          "openai": {
            "models": {
              "gpt-5": { "cost": { "input": 1.25, "output": 10.0, "cache_read": 0.125 } },
              "gpt-4o": { "cost": { "input": 2.5, "output": 10.0, "cache_read": 1.25 } }
            }
          }
        }
        """.utf8)

        let newJSON = Data("""
        {
          "google": {
            "models": {
              "gemini-4-neon": { "cost": { "input": 9.99, "output": 20.0, "cache_read": 0.5 } },
              "gemini-2.5-flash": { "cost": { "input": 0.3, "output": 2.5, "cache_read": 0.075 } }
            }
          },
          "anthropic": {
            "models": {
              "claude-sonnet-4-5": { "cost": { "input": 3.0, "output": 15.0, "cache_read": 0.3, "cache_write": 3.75 } },
              "claude-opus-4-1": { "cost": { "input": 15.0, "output": 75.0, "cache_read": 1.5, "cache_write": 18.75 } }
            }
          },
          "openai": {
            "models": {
              "gpt-5": { "cost": { "input": 1.25, "output": 10.0, "cache_read": 0.125 } },
              "gpt-4o": { "cost": { "input": 2.5, "output": 10.0, "cache_read": 1.25 } }
            }
          }
        }
        """.utf8)

        final class CounterBox: @unchecked Sendable {
            private let lock = NSLock()
            var count = 0
            func next() -> Int {
                lock.lock()
                defer { lock.unlock() }
                count += 1
                return count
            }
        }
        let counter = CounterBox()
        let (firstEnteredStream, firstEnteredCont) = AsyncStream<Void>.makeStream()
        let (releaseFirstStream, releaseFirstCont) = AsyncStream<Void>.makeStream()

        let service = ModelPricingService(
            cacheDirectory: dir,
            routeTransport: { _, _, _, _ in
                let seq = counter.next()
                if seq == 1 {
                    firstEnteredCont.yield()
                    firstEnteredCont.finish()
                    for await _ in releaseFirstStream {
                        break
                    }
                    return HTTPByteResponse(statusCode: 200, etag: "\"etag-old\"", data: oldJSON)
                } else {
                    return HTTPByteResponse(statusCode: 200, etag: "\"etag-new\"", data: newJSON)
                }
            }
        )

        let tOld = Date(timeIntervalSince1970: 1_796_126_400)
        let tNew = Date(timeIntervalSince1970: 1_796_126_500)

        let slowTask = Task {
            try await service.refreshRemote(policy: .direct, now: tOld)
        }
        for await _ in firstEnteredStream { break }

        let fastOutcome = try await service.refreshRemote(policy: .direct, now: tNew)
        let expectedNewRate = Decimal(string: "9.99", locale: Locale(identifier: "en_US_POSIX"))!
        #expect(fastOutcome.catalog.resolvePricing(for: "gemini-4-neon")?.baseRates.inputPerMillion == expectedNewRate)

        releaseFirstCont.yield()
        releaseFirstCont.finish()
        _ = try await slowTask.value

        // In-memory state MUST retain the newer generation's catalog, ETag, and timestamp
        let snapshot = try #require(await service.persistedStateSnapshot())
        #expect(snapshot.lastSuccessfulRefreshAt == tNew)
        #expect(snapshot.etagsByURL[ModelPricingService.defaultPrimaryURL.absoluteString] == "\"etag-new\"")
        #expect(snapshot.catalog.resolvePricing(for: "gemini-4-neon")?.baseRates.inputPerMillion == expectedNewRate)

        // Disk cache MUST ALSO retain the newer generation (never overwritten by slow older response)
        let reloaded = ModelPricingService(cacheDirectory: dir)
        let loaded = await reloaded.loadCachedState(now: tNew.addingTimeInterval(60))
        #expect(loaded.lastRefreshedAt == tNew)
        #expect(loaded.catalog.resolvePricing(for: "gemini-4-neon")?.baseRates.inputPerMillion == expectedNewRate)
    }

    // MARK: - Conversation Summaries DB & Client Surface Tests

    private static func createConversationSummariesDB(
        at url: URL,
        walMode: Bool,
        rows: [(
            id: String,
            title: String?,
            workspaceURIs: String?,
            parentID: String?,
            nestingDepth: Int,
            agentName: String?,
            lastModifiedTime: String?,
            appDataDir: String?
        )]
    ) throws -> OpaquePointer? {
        let db = try openWritableDB(at: url)
        if walMode {
            try execSQL(db, "PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0;")
        }
        try execSQL(db, """
        CREATE TABLE conversation_summaries (
            conversation_id TEXT PRIMARY KEY,
            title TEXT,
            workspace_uris TEXT,
            parent_conversation_id TEXT,
            nesting_depth INTEGER,
            agent_name TEXT,
            last_modified_time TEXT,
            app_data_dir TEXT,
            source TEXT,
            group_id TEXT,
            battle_id TEXT
        );
        """)

        let insertSQL = """
        INSERT INTO conversation_summaries (
            conversation_id, title, workspace_uris, parent_conversation_id,
            nesting_depth, agent_name, last_modified_time, app_data_dir,
            source, group_id, battle_id
        ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, '', '', '');
        """
        var stmt: OpaquePointer?
        #expect(sqlite3_prepare_v2(db, insertSQL, -1, &stmt, nil) == SQLITE_OK)
        defer { sqlite3_finalize(stmt) }

        func bindOptText(_ idx: Int32, _ value: String?) {
            if let value {
                sqlite3_bind_text(stmt, idx, value, -1, sqliteTransient)
            } else {
                sqlite3_bind_null(stmt, idx)
            }
        }

        for row in rows {
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
            sqlite3_bind_text(stmt, 1, row.id, -1, sqliteTransient)
            bindOptText(2, row.title)
            bindOptText(3, row.workspaceURIs)
            bindOptText(4, row.parentID)
            sqlite3_bind_int64(stmt, 5, Int64(row.nestingDepth))
            bindOptText(6, row.agentName)
            bindOptText(7, row.lastModifiedTime)
            bindOptText(8, row.appDataDir)
            #expect(sqlite3_step(stmt) == SQLITE_DONE)
        }

        if walMode {
            // Keep writer connection open so -wal/-shm sidecars remain active with uncheckpointed rows
            return db
        } else {
            sqlite3_close(db)
            return nil
        }
    }

    @Test("AntigravityUsageCollector reads conversation_summaries.db (idle zero-write + active WAL), deduplicates across roots, tags clientSurface, and caches under schema v3")
    func conversationSummariesIdleWalDedupAndCache() async throws {
        let dir = try Self.makeTempDir("conv-summaries")
        defer { try? FileManager.default.removeItem(at: dir) }

        let desktopRoot = dir.appendingPathComponent("antigravity", isDirectory: true)
        let cliRoot = dir.appendingPathComponent("antigravity-cli", isDirectory: true)
        let cacheURL = dir.appendingPathComponent("usage-cache.json", isDirectory: false)

        // Desktop root: 1 conversation DB + idle (no -wal/-shm) conversation_summaries.db
        let desktopConvDB = desktopRoot.appendingPathComponent("conversations/conv-root.db")
        let convHandle = try Self.openWritableDB(at: desktopConvDB)
        try Self.createAntigravitySchema(convHandle)
        try Self.insertStep(
            convHandle,
            idx: 1,
            stepType: 15,
            status: 3,
            metadata: Self.makeStepMetadataBlob(epochSeconds: 1_796_120_000, generationIndex: 0)
        )
        try Self.insertGenMetadata(
            convHandle,
            idx: 0,
            data: Self.makeGenMetadataBlob(canonicalModel: "gemini-4-neon", inputTokens: 12_000, outputTokens: 800, cacheReadTokens: 60_000)
        )
        sqlite3_close(convHandle)

        let desktopSummaryURL = desktopRoot.appendingPathComponent("conversation_summaries.db")
        _ = try Self.createConversationSummariesDB(
            at: desktopSummaryURL,
            walMode: false,
            rows: [
                (
                    id: "conv-root",
                    title: "Himalaya Desktop Session",
                    workspaceURIs: #"["file:///workspace/himalaya-repo"]"#,
                    parentID: nil,
                    nestingDepth: 0,
                    agentName: nil,
                    lastModifiedTime: "2026-12-01T10:00:00Z",
                    appDataDir: "antigravity"
                ),
                (
                    id: "conv-sub-1",
                    title: "Core Worker",
                    workspaceURIs: #"["file:///workspace/.gemini/antigravity/worktrees/conv-root/swarm-core"]"#,
                    parentID: "conv-root",
                    nestingDepth: 1,
                    agentName: "core-infra-dev",
                    lastModifiedTime: "2026-12-01T10:05:00Z",
                    appDataDir: "antigravity"
                )
            ]
        )

        // CLI root: 1 transcript + active WAL conversation_summaries.db containing a mirrored row for conv-root (with app_data_dir="antigravity") and a native CLI row
        let cliTranscriptURL = cliRoot.appendingPathComponent("brain/conv-cli/.system_generated/logs/transcript_full.jsonl")
        try FileManager.default.createDirectory(at: cliTranscriptURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let cliLine = #"{"step_index":1,"type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-01T11:00:00Z","model":"claude-sonnet-4-6","input_tokens":5000,"output_tokens":900,"cache_read_tokens":20000}"# + "\n"
        try Data(cliLine.utf8).write(to: cliTranscriptURL)

        let cliSummaryURL = cliRoot.appendingPathComponent("conversation_summaries.db")
        let walWriter = try Self.createConversationSummariesDB(
            at: cliSummaryURL,
            walMode: true,
            rows: [
                // Mirrored sparse row for conv-root inside antigravity-cli with app_data_dir="antigravity"
                (
                    id: "conv-root",
                    title: nil,
                    workspaceURIs: #"[]"#,
                    parentID: nil,
                    nestingDepth: 0,
                    agentName: nil,
                    lastModifiedTime: "2026-12-01T09:00:00Z",
                    appDataDir: "antigravity"
                ),
                // Native CLI session written in active WAL mode
                (
                    id: "conv-cli",
                    title: "CLI Audit Run",
                    workspaceURIs: #"["file:///workspace/.gemini/antigravity-cli/worktrees/tmp","file:///workspace/Projects/ColabFleet"]"#,
                    parentID: nil,
                    nestingDepth: 0,
                    agentName: nil,
                    lastModifiedTime: "2026-12-01T11:00:00Z",
                    appDataDir: "antigravity-cli"
                )
            ]
        )
        defer {
            if let walWriter { sqlite3_close(walWriter) }
        }
        #expect(FileManager.default.fileExists(atPath: cliSummaryURL.path + "-wal"))

        let collector = AntigravityUsageCollector(roots: [desktopRoot, cliRoot], cacheFileURL: cacheURL)
        let first = try await collector.collect()

        // Zero-write verification on idle desktop summary DB: NO -wal or -shm sidecars created!
        #expect(!FileManager.default.fileExists(atPath: desktopSummaryURL.path + "-wal"))
        #expect(!FileManager.default.fileExists(atPath: desktopSummaryURL.path + "-shm"))

        // Turns tagged with actual scan root clientSurface
        let desktopTurn = try #require(first.turns.first { $0.conversationID == "conv-root" })
        #expect(desktopTurn.clientSurface == .antigravity)
        let cliTurn = try #require(first.turns.first { $0.conversationID == "conv-cli" })
        #expect(cliTurn.clientSurface == .antigravityCLI)

        // Metadata deduplicated: desktop richer row wins for conv-root, active WAL CLI row parsed,
        // and non-worktree URI chosen over worktree URI from workspace_uris array!
        #expect(first.conversationMetadata.count == 3)
        let rootMeta = try #require(first.conversationMetadata["conv-root"])
        #expect(rootMeta.title == "Himalaya Desktop Session")
        #expect(rootMeta.workspaceURI == "file:///workspace/himalaya-repo")
        #expect(rootMeta.clientSurface == .antigravity)

        let subMeta = try #require(first.conversationMetadata["conv-sub-1"])
        #expect(subMeta.parentConversationID == "conv-root")
        #expect(subMeta.nestingDepth == 1)
        #expect(subMeta.agentName == "core-infra-dev")

        let cliMeta = try #require(first.conversationMetadata["conv-cli"])
        #expect(cliMeta.title == "CLI Audit Run")
        #expect(cliMeta.workspaceURI == "file:///workspace/Projects/ColabFleet")
        #expect(cliMeta.clientSurface == .antigravityCLI)

        // Cache schema version is bumped to 5 (SQLite WAL) and second collect hits cache + preserves contentRevision
        #expect(AntigravityUsageCollector.cacheSchemaVersion == 5)
        let cacheData = try Data(contentsOf: cacheURL)
        #expect(cacheData.prefix(16) == Data("SQLite format 3\0".utf8))
        var cacheDB: OpaquePointer?
        #expect(sqlite3_open_v2(cacheURL.path, &cacheDB, SQLITE_OPEN_READONLY, nil) == SQLITE_OK)
        defer { if let cacheDB { _ = sqlite3_close(cacheDB) } }
        var versionStmt: OpaquePointer?
        #expect(
            sqlite3_prepare_v2(
                cacheDB,
                "SELECT value FROM cache_meta WHERE key = 'schema_version'",
                -1,
                &versionStmt,
                nil
            ) == SQLITE_OK
        )
        defer { if let versionStmt { _ = sqlite3_finalize(versionStmt) } }
        #expect(sqlite3_step(versionStmt) == SQLITE_ROW)
        let storedVersion = sqlite3_column_text(versionStmt, 0).map { String(cString: $0) }
        #expect(storedVersion == "5")

        let second = try await collector.collect()
        #expect(second.conversationMetadata == first.conversationMetadata)
        #expect(second.contentRevision == first.contentRevision)
        #expect(second.cacheHits >= 4) // 1 conv DB + 1 transcript + 2 summary DBs
    }

    @Test("AntigravityUsageCollector rejects symlinked conversation_summaries.db and degrades gracefully on missing or foreign schema")
    func conversationSummariesSymlinkAndGracefulDegradation() async throws {
        let dir = try Self.makeTempDir("conv-summaries-safety")
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. Symlinked conversation_summaries.db -> rejected non-fatally while turns still collect
        let symlinkRoot = dir.appendingPathComponent("antigravity", isDirectory: true)
        let externalDB = dir.appendingPathComponent("external-summaries.db")
        _ = try Self.createConversationSummariesDB(
            at: externalDB,
            walMode: false,
            rows: [
                (id: "conv-sym", title: "Should Be Rejected", workspaceURIs: #"["file:///tmp/repo"]"#, parentID: nil, nestingDepth: 0, agentName: nil, lastModifiedTime: nil, appDataDir: "antigravity")
            ]
        )
        try FileManager.default.createDirectory(at: symlinkRoot, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: symlinkRoot.appendingPathComponent("conversation_summaries.db"),
            withDestinationURL: externalDB
        )
        let symTranscript = symlinkRoot.appendingPathComponent("brain/conv-sym/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: symTranscript.deletingLastPathComponent(), withIntermediateDirectories: true)
        let line = #"{"step_index":1,"type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-01T10:00:00Z","model":"gemini-4-neon","input_tokens":1000,"output_tokens":200}"# + "\n"
        try Data(line.utf8).write(to: symTranscript)

        let symCollector = AntigravityUsageCollector(roots: [symlinkRoot], cacheFileURL: nil)
        let symResult = try await symCollector.collect()
        #expect(symResult.turns.count == 1)
        #expect(symResult.conversationMetadata.isEmpty)

        // 2. Foreign schema conversation_summaries.db -> non-fatal graceful empty metadata
        let foreignRoot = dir.appendingPathComponent("antigravity-ide", isDirectory: true)
        try FileManager.default.createDirectory(at: foreignRoot, withIntermediateDirectories: true)
        let foreignDBURL = foreignRoot.appendingPathComponent("conversation_summaries.db")
        let foreignDB = try Self.openWritableDB(at: foreignDBURL)
        try Self.execSQL(foreignDB, "CREATE TABLE unrelated_table (id INTEGER PRIMARY KEY, val TEXT);")
        sqlite3_close(foreignDB)

        let foreignTranscript = foreignRoot.appendingPathComponent("brain/conv-ide/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: foreignTranscript.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(line.utf8).write(to: foreignTranscript)

        let foreignCollector = AntigravityUsageCollector(roots: [foreignRoot], cacheFileURL: nil)
        let foreignResult = try await foreignCollector.collect()
        #expect(foreignResult.turns.count == 1)
        #expect(foreignResult.turns[0].clientSurface == .antigravityIDE)
        #expect(foreignResult.conversationMetadata.isEmpty)

        // 3. Truncated / corrupted conversation_summaries.db -> non-fatal graceful degradation
        let corruptRoot = dir.appendingPathComponent("antigravity-acp", isDirectory: true)
        try FileManager.default.createDirectory(at: corruptRoot, withIntermediateDirectories: true)
        let corruptDBURL = corruptRoot.appendingPathComponent("conversation_summaries.db")
        try Data("SQLite format 3\0corrupt-truncated-header".utf8).write(to: corruptDBURL)
        let corruptTranscript = corruptRoot.appendingPathComponent("brain/conv-acp/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: corruptTranscript.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(line.utf8).write(to: corruptTranscript)

        let corruptCollector = AntigravityUsageCollector(roots: [corruptRoot], cacheFileURL: nil)
        let corruptResult = try await corruptCollector.collect()
        #expect(corruptResult.turns.count == 1)
        #expect(corruptResult.turns[0].clientSurface == .antigravityACP)
        #expect(corruptResult.conversationMetadata.isEmpty)

        // 4. Busy / exclusive-locked WAL conversation_summaries.db -> skips cleanly, preserves cached metadata & turns
        let busyRoot = dir.appendingPathComponent("antigravity-cli", isDirectory: true)
        let busySummaryURL = busyRoot.appendingPathComponent("conversation_summaries.db")
        let busyCacheURL = dir.appendingPathComponent("busy-summary-cache.json")
        let busyTranscript = busyRoot.appendingPathComponent("brain/conv-busy/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: busyTranscript.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(line.utf8).write(to: busyTranscript)

        let writer = try #require(
            try Self.createConversationSummariesDB(
                at: busySummaryURL,
                walMode: true,
                rows: [
                    (
                        id: "conv-busy",
                        title: "Cached Before Lock",
                        workspaceURIs: #"["file:///workspace/BusyRepo"]"#,
                        parentID: nil,
                        nestingDepth: 0,
                        agentName: nil,
                        lastModifiedTime: "2026-12-01T10:00:00Z",
                        appDataDir: "antigravity-cli"
                    )
                ]
            )
        )
        defer {
            _ = try? Self.execSQL(writer, "PRAGMA locking_mode=NORMAL; SELECT 1 FROM conversation_summaries LIMIT 1;")
            sqlite3_close(writer)
        }

        let busyCollector = AntigravityUsageCollector(roots: [busyRoot], cacheFileURL: busyCacheURL)
        let warmed = try await busyCollector.collect()
        #expect(warmed.skippedBusySummaryDBs == 0)
        #expect(warmed.conversationMetadata["conv-busy"]?.title == "Cached Before Lock")

        // Acquire EXCLUSIVE WAL lock and COMMIT so -wal advances on disk (invalidating fingerprint cache)
        // while keeping EXCLUSIVE lock held under locking_mode=EXCLUSIVE!
        try Self.execSQL(writer, "PRAGMA locking_mode=EXCLUSIVE; BEGIN EXCLUSIVE;")
        try Self.execSQL(
            writer,
            "UPDATE conversation_summaries SET title = 'Locked Exclusive v2' WHERE conversation_id = 'conv-busy';"
        )
        try Self.execSQL(writer, "COMMIT;")

        let duringBusy = try await busyCollector.collect()
        #expect(duringBusy.turns.count == 1)
        #expect(duringBusy.skippedBusySummaryDBs == 1)
        #expect(duringBusy.conversationMetadata["conv-busy"]?.title == "Cached Before Lock")

        // Release exclusive lock and verify updated summary metadata recovers cleanly.
        try Self.execSQL(writer, "PRAGMA locking_mode=NORMAL; SELECT 1 FROM conversation_summaries LIMIT 1;")
        let afterUnlock = try await busyCollector.collect()
        #expect(afterUnlock.skippedBusySummaryDBs == 0)
        #expect(afterUnlock.conversationMetadata["conv-busy"]?.title == "Locked Exclusive v2")
    }

    @Test("Adversarial SQLite collector fuzz: symlink loop, 0-byte/random-garbage DB, missing columns, NULL fields, malformed workspace JSON, extreme nesting_depth (-5 & 999999), and parent cycles")
    func testHostileSQLiteConversationSummariesFuzz() async throws {
        let dir = try Self.makeTempDir("hostile-sqlite-fuzz")
        defer { try? FileManager.default.removeItem(at: dir) }

        let line = #"{"step_index":1,"type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-01T10:00:00Z","model":"gemini-4-neon-xhigh","input_tokens":2000,"output_tokens":300,"cache_read_tokens":5000}"# + "\n"

        // 1. Symlink loop (loop-a -> loop-b -> loop-a) at conversation_summaries.db
        let loopRoot = dir.appendingPathComponent("loop-root/antigravity", isDirectory: true)
        try FileManager.default.createDirectory(at: loopRoot, withIntermediateDirectories: true)
        let loopA = loopRoot.appendingPathComponent("conversation_summaries.db")
        let loopB = loopRoot.appendingPathComponent("loop-target.db")
        try FileManager.default.createSymbolicLink(at: loopA, withDestinationURL: loopB)
        try FileManager.default.createSymbolicLink(at: loopB, withDestinationURL: loopA)
        let loopTranscript = loopRoot.appendingPathComponent("brain/conv-loop/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: loopTranscript.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(line.utf8).write(to: loopTranscript)

        let loopResult = try await AntigravityUsageCollector(roots: [loopRoot], cacheFileURL: nil).collect()
        #expect(loopResult.turns.count == 1)
        #expect(loopResult.conversationMetadata.isEmpty)

        // 2. 0-byte empty file and random garbage bytes at conversation_summaries.db
        for (name, payload) in [("zero", Data()), ("garbage", Data((0..<4096).map { UInt8(($0 * 37 + 13) & 0xFF) }))] {
            let root = dir.appendingPathComponent("\(name)-root/antigravity-cli", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try payload.write(to: root.appendingPathComponent("conversation_summaries.db"))
            let tr = root.appendingPathComponent("brain/conv-\(name)/.system_generated/logs/transcript.jsonl")
            try FileManager.default.createDirectory(at: tr.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(line.utf8).write(to: tr)

            let res = try await AntigravityUsageCollector(roots: [root], cacheFileURL: nil).collect()
            #expect(res.turns.count == 1)
            #expect(res.conversationMetadata.isEmpty)
        }

        // 3. Minimal missing-columns schema: ONLY `conversation_id` column exists
        let minimalRoot = dir.appendingPathComponent("minimal-root/antigravity-ide", isDirectory: true)
        try FileManager.default.createDirectory(at: minimalRoot, withIntermediateDirectories: true)
        let minDBURL = minimalRoot.appendingPathComponent("conversation_summaries.db")
        let minDB = try Self.openWritableDB(at: minDBURL)
        try Self.execSQL(minDB, "CREATE TABLE conversation_summaries (conversation_id TEXT);")
        try Self.execSQL(minDB, "INSERT INTO conversation_summaries (conversation_id) VALUES ('conv-min'), (NULL);")
        sqlite3_close(minDB)
        let minTr = minimalRoot.appendingPathComponent("brain/conv-min/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: minTr.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(line.utf8).write(to: minTr)

        let minRes = try await AntigravityUsageCollector(roots: [minimalRoot], cacheFileURL: nil).collect()
        #expect(minRes.turns.count == 1)
        let minMeta = try #require(minRes.conversationMetadata["conv-min"])
        #expect(minMeta.title == nil)
        #expect(minMeta.workspaceURI == nil)
        #expect(minMeta.nestingDepth == 0)
        #expect(minMeta.clientSurface == .antigravityIDE)

        // 4. Hostile valid SQLite rows: NULLs, malformed workspace JSON, negative & huge nesting_depth, self-loop & 3-cycle
        let hostileRoot = dir.appendingPathComponent("hostile-root/antigravity", isDirectory: true)
        try FileManager.default.createDirectory(at: hostileRoot, withIntermediateDirectories: true)
        let hostileDBURL = hostileRoot.appendingPathComponent("conversation_summaries.db")
        let hostileDB = try Self.createConversationSummariesDB(
            at: hostileDBURL,
            walMode: false,
            rows: [
                (
                    id: "self-cyc",
                    title: nil,
                    workspaceURIs: "{not-valid-json",
                    parentID: "self-cyc",
                    nestingDepth: -5,
                    agentName: nil,
                    lastModifiedTime: nil,
                    appDataDir: nil
                ),
                (
                    id: "cyc-1",
                    title: "Cycle 1",
                    workspaceURIs: "[123, null, \"\"]",
                    parentID: "cyc-2",
                    nestingDepth: 999_999,
                    agentName: "worker-cyc",
                    lastModifiedTime: "2026-12-01T10:00:00Z",
                    appDataDir: "antigravity"
                ),
                (
                    id: "cyc-2",
                    title: "Cycle 2",
                    workspaceURIs: #"["file:///workspace/CycleRepo"]"#,
                    parentID: "cyc-3",
                    nestingDepth: 2,
                    agentName: nil,
                    lastModifiedTime: "2026-12-01T10:00:00Z",
                    appDataDir: "antigravity"
                ),
                (
                    id: "cyc-3",
                    title: nil,
                    workspaceURIs: nil,
                    parentID: "cyc-1",
                    nestingDepth: -999,
                    agentName: nil,
                    lastModifiedTime: nil,
                    appDataDir: nil
                )
            ]
        )
        if let hostileDB { sqlite3_close(hostileDB) }

        for conv in ["self-cyc", "cyc-1", "cyc-2", "cyc-3"] {
            let tr = hostileRoot.appendingPathComponent("brain/\(conv)/.system_generated/logs/transcript.jsonl")
            try FileManager.default.createDirectory(at: tr.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(line.utf8).write(to: tr)
        }

        let hostileRes = try await AntigravityUsageCollector(roots: [hostileRoot], cacheFileURL: nil).collect()
        #expect(hostileRes.turns.count == 4)
        #expect(hostileRes.conversationMetadata["self-cyc"]?.nestingDepth == 0)
        #expect(hostileRes.conversationMetadata["self-cyc"]?.workspaceURI == nil)
        #expect(hostileRes.conversationMetadata["cyc-1"]?.nestingDepth == 64)
        #expect(hostileRes.conversationMetadata["cyc-3"]?.nestingDepth == 0)

        // End-to-end aggregation over hostile cyclic metadata terminates cleanly & preserves conservation
        let snap = UsageAggregator.aggregate(
            turns: hostileRes.turns,
            catalog: BundledPricingSnapshot.defaultCatalog,
            timeRange: .all,
            now: Date(timeIntervalSince1970: 1_796_126_400),
            conversationMetadata: hostileRes.conversationMetadata
        )
        #expect(snap.totalRequests == 4)
        #expect(snap.sessionTrees.count == 2) // "self-cyc" + collapsed 3-cycle rooted at "cyc-1"
        #expect(snap.workspaces.reduce(0) { $0 + $1.requestCount } == 4)
        #expect(snap.effortTiers.reduce(0) { $0 + $1.requestCount } == 4)
        #expect(snap.clientSurfaces.reduce(0) { $0 + $1.requestCount } == 4)
    }

    @Test("Bounded parallel scan across 36 mixed SQLite + JSONL files produces bit-identical deduplicated results and fast warm cache hydration")
    func boundedParallelMixedScanDeterminismAndCache() async throws {
        let dir = try Self.makeTempDir("parallel-36-mixed")
        defer { try? FileManager.default.removeItem(at: dir) }

        let rootA = dir.appendingPathComponent("antigravity", isDirectory: true)
        let rootB = dir.appendingPathComponent("antigravity-cli", isDirectory: true)
        let cacheURL = dir.appendingPathComponent("cache/usage-cache.json", isDirectory: false)

        let dbCount = 18
        let transcriptCount = 18

        // Create 18 SQLite conversation DBs (9 in rootA, 9 in rootB) with 2 steps each (36 Path A turns).
        for idx in 0..<dbCount {
            let root = (idx % 2 == 0) ? rootA : rootB
            let convID = String(format: "par-conv-%02d", idx)
            let dbURL = root
                .appendingPathComponent("conversations", isDirectory: true)
                .appendingPathComponent("\(convID).db", isDirectory: false)
            let db = try Self.openWritableDB(at: dbURL)
            defer { _ = sqlite3_close(db) }
            try Self.createAntigravitySchema(db)
            if idx % 3 == 0 {
                try Self.execSQL(db, "PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0;")
            } else {
                try Self.execSQL(db, "PRAGMA journal_mode=DELETE;")
            }
            for step in 1...2 {
                let genIdx = step - 1
                try Self.insertStep(
                    db,
                    idx: Int64(step),
                    stepType: 15,
                    status: 3,
                    metadata: Self.makeStepMetadataBlob(
                        epochSeconds: 1_796_120_000 + Int64(idx * 60 + step * 10),
                        generationIndex: genIdx,
                        omitZeroTag3: genIdx == 0
                    )
                )
                try Self.insertGenMetadata(
                    db,
                    idx: Int64(genIdx),
                    data: Self.makeGenMetadataBlob(
                        canonicalModel: (idx % 2 == 0) ? "gemini-4-neon" : "claude-sonnet-4-6",
                        displayLabel: (idx % 2 == 0) ? "Gemini 4 Neon (High)" : "Claude Sonnet 4.6",
                        ttftMs: 900 + Int64(idx * 10),
                        streamingMs: 2_500 + Int64(step * 100),
                        inputTokens: 4_000 + Int64(idx * 100),
                        outputTokens: 600 + Int64(step * 50),
                        cacheWriteTokens: (idx % 2 == 1) ? 1_200 : 0,
                        cacheReadTokens: 18_000 + Int64(idx * 250),
                        thinkingTokens: 200,
                        responseOutputTokens: 400 + Int64(step * 50),
                        responseId: "resp-\(idx)-\(step)"
                    )
                )
            }
        }

        // Create 18 JSONL transcripts:
        // - First 6 overlap with par-conv-00..05 step 1 (Path A MUST strictly win!) and add unique step 3.
        // - Next 12 are transcript-only conversations par-jsonl-06..17 with 2 unique steps each.
        for idx in 0..<transcriptCount {
            let root = (idx % 2 == 0) ? rootA : rootB
            let convID = (idx < 6)
                ? String(format: "par-conv-%02d", idx)
                : String(format: "par-jsonl-%02d", idx)
            let logsDir = root.appendingPathComponent("brain/\(convID)/.system_generated/logs", isDirectory: true)
            try FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true)
            let fileName = (idx % 2 == 0) ? "transcript_full.jsonl" : "transcript.jsonl"
            let url = logsDir.appendingPathComponent(fileName, isDirectory: false)

            var lines: [String] = [
                #"{"step_index":0,"type":"TOOL_CALL","status":"DONE","content":"ignored-tool-payload"}"#
            ]
            if idx < 6 {
                // Overlapping step 1 (should lose to SQLite Path A) + unique step 3
                lines.append(#"{"step_index":1,"type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-01T10:00:00Z","model":"gemini-4-hydrogen-low","input_tokens":999,"output_tokens":111}"#)
                lines.append(#"{"step_index":3,"type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-01T10:05:00Z","model":"gemini-4-hydrogen-medium","input_tokens":2000,"output_tokens":300,"cache_read_tokens":5000}"#)
            } else {
                lines.append(#"{"step_index":1,"type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-01T10:10:00Z","model":"gemini-4-carbon-high","input_tokens":3000,"output_tokens":450,"cache_read_tokens":9000}"#)
                lines.append(#"{"step_index":2,"type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-01T10:12:00Z","model":"gemini-4-carbon-high","input_tokens":3500,"output_tokens":500,"cache_read_tokens":11000}"#)
            }
            try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: url)
        }

        // Expected unique deduplicated turns: 18*2 (SQLite) + 6*1 (unique JSONL step 3) + 12*2 (JSONL-only) = 66 turns.
        let coldCollector = AntigravityUsageCollector(roots: [rootA, rootB], cacheFileURL: cacheURL)
        let cold = try await coldCollector.collect(now: Date(timeIntervalSince1970: 1_796_126_400))
        #expect(cold.scannedDatabases == dbCount)
        #expect(cold.scannedTranscripts == transcriptCount)
        #expect(cold.skippedBusyDatabases == 0)
        #expect(cold.cacheHits == 0)
        #expect(cold.turns.count == 66)

        // Verify Path A strictly won over Path B on overlapping (par-conv-00..05, step 1).
        for idx in 0..<6 {
            let convID = String(format: "par-conv-%02d", idx)
            let overlap = try #require(cold.turns.first { $0.conversationID == convID && $0.stepIndex == 1 })
            #expect(overlap.source == .sqliteProtobuf)
            #expect(overlap.hasNativeTiming == true)
            #expect(overlap.inputTokens == 4_000 + Int64(idx * 100))
        }

        // Repeat cold uncached parallel scans 3x and assert 100% bit-identical turns & ordering.
        for _ in 0..<3 {
            let uncached = AntigravityUsageCollector(roots: [rootA, rootB], cacheFileURL: nil)
            let run = try await uncached.collect(now: Date(timeIntervalSince1970: 1_796_126_400))
            #expect(run.scannedDatabases == dbCount)
            #expect(run.scannedTranscripts == transcriptCount)
            #expect(run.turns == cold.turns)
        }

        // Fresh collector hydrates from persisted disk cache with 36 cache hits and zero rescans.
        #expect(FileManager.default.fileExists(atPath: cacheURL.path))
        let warmCollector = AntigravityUsageCollector(roots: [rootA, rootB], cacheFileURL: cacheURL)
        let warm = try await warmCollector.collect(now: Date(timeIntervalSince1970: 1_796_126_500))
        #expect(warm.scannedDatabases == 0)
        #expect(warm.scannedTranscripts == 0)
        #expect(warm.cacheHits == dbCount + transcriptCount)
        #expect(warm.turns == cold.turns)
    }

    // MARK: - 14. Track 1C [C1]: 3-Tier Pricing Attempt Diagnostics & Non-Downgrade Cache Semantics

    @Test("C1: PricingTierAttemptReport records honest primary/fallback results, preserves primaryError on dual failure, and distinguishes retained remote cache from bundled takeover")
    func pricingServiceThreeTierAttemptReportAndNonDowngradeInvariant() async throws {
        let dir = try Self.makeTempDir("pricing-tier-report")
        defer { try? FileManager.default.removeItem(at: dir) }

        let t0 = Date(timeIntervalSince1970: 1_796_200_000)
        let t1 = t0.addingTimeInterval(1_800)
        let t2 = t1.addingTimeInterval(1_800)
        let t3 = t2.addingTimeInterval(1_800)

        // Hydrated report helper semantics: cold -> bundled active; cached -> remote active with honest staleness.
        #expect(PricingTierAttemptReport.forHydratedCache(source: nil, isStale: true) == .bundledOnly)
        #expect(
            PricingTierAttemptReport.forHydratedCache(source: .modelsDev, isStale: false) == PricingTierAttemptReport(
                modelsDev: .active,
                liteLLM: .standby,
                bundledSnapshot: .standby,
                retainedStaleRemoteCache: false
            )
        )
        #expect(
            PricingTierAttemptReport.forHydratedCache(source: .liteLLM, isStale: true) == PricingTierAttemptReport(
                modelsDev: .standby,
                liteLLM: .active,
                bundledSnapshot: .standby,
                retainedStaleRemoteCache: true
            )
        )

        // Phase A: Dual failure WITHOUT any remote cache -> bundledSnapshot MUST become `.active`
        // (`retainedStaleRemoteCache == false`), and BOTH distinct failure reasons MUST survive!
        let coldRecorder = RecordedRequests()
        let coldService = ModelPricingService(
            cacheDirectory: nil,
            transport: { request, proxy, maxBytes in
                coldRecorder.record(request: request, proxy: proxy, maxBytes: maxBytes)
                if request.url == ModelPricingService.defaultPrimaryURL {
                    throw HTTPClientError.networkFailed("DNS lookup failed for models.dev")
                }
                return HTTPByteResponse(statusCode: 200, etag: nil, data: Data("not-valid-json".utf8))
            }
        )

        do {
            _ = try await coldService.refreshRemote(policy: .direct, now: t0)
            Issue.record("Expected dual-source failure on cold service")
        } catch let error as PricingRefreshError {
            #expect(error.primaryReason == .networkError("DNS lookup failed for models.dev"))
            #expect(error.primaryFailureKind == .networkError)
            #expect(error.failureKind == .invalidPayload)
            #expect(error.fallbackFailureKind == .invalidPayload)
            if case .invalidPayload = error.reason {
                // Expected malformed JSON fallback reason
            } else {
                Issue.record("Expected .invalidPayload fallback reason, got \(error.reason)")
            }
            #expect(error.errorDescription?.contains("primary models.dev error") == true)
            #expect(
                error.tierReport == PricingTierAttemptReport(
                    modelsDev: .failed(.networkError),
                    liteLLM: .failed(.invalidPayload),
                    bundledSnapshot: .active,
                    retainedStaleRemoteCache: false
                )
            )
        }
        #expect(coldRecorder.snapshot().count == 2)

        // Phase B: Stateful progression across primary success -> fallback rescue -> dual failure with retained cache -> fail-closed block.
        enum Stage: Sendable {
            case primaryOK
            case primary304
            case primaryHTTP503FallbackOK
            case dualFailureDistinct
        }

        final class StageController: @unchecked Sendable {
            private let lock = NSLock()
            private var stage: Stage = .primaryOK
            private var networkCallCount = 0

            func setStage(_ next: Stage) {
                lock.lock()
                stage = next
                lock.unlock()
            }

            func nextCall() -> Stage {
                lock.lock()
                defer { lock.unlock() }
                networkCallCount += 1
                return stage
            }

            func calls() -> Int {
                lock.lock()
                defer { lock.unlock() }
                return networkCallCount
            }
        }

        let controller = StageController()
        let service = ModelPricingService(
            cacheDirectory: dir,
            transport: { request, _, _ in
                let stage = controller.nextCall()
                if request.url == ModelPricingService.defaultPrimaryURL {
                    switch stage {
                    case .primaryOK:
                        return HTTPByteResponse(statusCode: 200, etag: "\"md-v1\"", data: Self.sampleModelsDevJSON)
                    case .primary304:
                        return HTTPByteResponse(statusCode: 304, etag: "\"md-v1\"", data: Data())
                    case .primaryHTTP503FallbackOK, .dualFailureDistinct:
                        return HTTPByteResponse(statusCode: 503, etag: nil, data: Data())
                    }
                }
                switch stage {
                case .primaryHTTP503FallbackOK:
                    return HTTPByteResponse(statusCode: 200, etag: "\"ll-v1\"", data: Self.sampleLiteLLMJSON)
                case .dualFailureDistinct:
                    return HTTPByteResponse(
                        statusCode: 200,
                        etag: "\"ll-bad\"",
                        data: Self.implausibleMissingGoogleLiteLLMJSON
                    )
                case .primaryOK, .primary304:
                    Issue.record("Fallback should not be called when primary succeeds")
                    return HTTPByteResponse(statusCode: 500, etag: nil, data: Data())
                }
            }
        )

        // B1: Primary 200 OK -> modelsDev=.active, liteLLM=.standby, bundledSnapshot=.standby
        let ok200 = try await service.refreshRemote(policy: .direct, now: t0)
        #expect(ok200.source == .modelsDev)
        #expect(
            ok200.tierReport == PricingTierAttemptReport(
                modelsDev: .active,
                liteLLM: .standby,
                bundledSnapshot: .standby,
                retainedStaleRemoteCache: false
            )
        )

        // B2: Primary 304 Not Modified -> modelsDev=.active, liteLLM=.standby, bundledSnapshot=.standby
        controller.setStage(.primary304)
        let ok304 = try await service.refreshRemote(policy: .direct, now: t1)
        #expect(ok304.wasNotModified)
        #expect(
            ok304.tierReport == PricingTierAttemptReport(
                modelsDev: .active,
                liteLLM: .standby,
                bundledSnapshot: .standby,
                retainedStaleRemoteCache: false
            )
        )

        // B3: Primary fails (HTTP 503) + LiteLLM succeeds -> modelsDev=.failed(.httpError), liteLLM=.active, bundledSnapshot=.standby
        controller.setStage(.primaryHTTP503FallbackOK)
        let rescued = try await service.refreshRemote(policy: .direct, now: t2)
        #expect(rescued.source == .liteLLM)
        #expect(
            rescued.tierReport == PricingTierAttemptReport(
                modelsDev: .failed(.httpError),
                liteLLM: .active,
                bundledSnapshot: .standby,
                retainedStaleRemoteCache: false
            )
        )

        // B4: Dual failure WITH verified remote cache -> retains remote cache (`retainedStaleRemoteCache == true`),
        // `bundledSnapshot` MUST remain `.standby` (NOT `.active`!), and both distinct errors survive.
        controller.setStage(.dualFailureDistinct)
        do {
            _ = try await service.refreshRemote(policy: .direct, now: t3)
            Issue.record("Expected dual failure when primary returns 503 and fallback returns implausible catalog")
        } catch let error as PricingRefreshError {
            #expect(
                error.primaryReason == .httpError(
                    statusCode: 503,
                    url: ModelPricingService.defaultPrimaryURL.absoluteString
                )
            )
            #expect(error.reason == .implausibleCatalog(source: .liteLLM))
            #expect(error.primaryFailureKind == .httpError)
            #expect(error.failureKind == .implausibleCatalog)
            #expect(
                error.tierReport == PricingTierAttemptReport(
                    modelsDev: .failed(.httpError),
                    liteLLM: .failed(.implausibleCatalog),
                    bundledSnapshot: .standby,
                    retainedStaleRemoteCache: true
                )
            )
        }

        // B5: Fail-closed policy on fresh service backed by the same persisted disk cache hydrates local state
        // without issuing ANY network calls and reports `retainedStaleRemoteCache == true`, `bundledSnapshot == .standby`.
        let callsBeforeBlocked = controller.calls()
        let diskBackedBlockedService = ModelPricingService(
            cacheDirectory: dir,
            transport: { _, _, _ in
                _ = controller.nextCall()
                throw HTTPClientError.networkFailed("Must never execute under blockedFailClosed")
            }
        )
        do {
            _ = try await diskBackedBlockedService.refreshRemote(policy: .blockedFailClosed, now: t3)
            Issue.record("Expected blockedFailClosed error")
        } catch let error as PricingRefreshError {
            #expect(error.reason == .blockedFailClosed)
            #expect(error.primaryReason == nil)
            #expect(error.failureKind == .proxyBlockedFailClosed)
            #expect(
                error.tierReport == PricingTierAttemptReport(
                    modelsDev: .failed(.proxyBlockedFailClosed),
                    liteLLM: .failed(.proxyBlockedFailClosed),
                    bundledSnapshot: .standby,
                    retainedStaleRemoteCache: true
                )
            )
        }
        #expect(controller.calls() == callsBeforeBlocked)
    }

    // MARK: - 15. Track 1C [C2 & C8]: skippedBusySummaryDBs Pass-Through & Path B JSONL Fail-Closed Fidelity

    @Test("C2 & C8: AntigravityUsageCollector surfaces skippedBusySummaryDBs across cold/warm passes and preserves Path B JSONL clientSurface with Fail-Closed native timing")
    func busySummaryDBsPassThroughAndPathBJSONLFailClosedFidelity() async throws {
        let dir = try Self.makeTempDir("busy-summary-and-jsonl-c2-c8")
        defer { try? FileManager.default.removeItem(at: dir) }

        let desktopRoot = dir.appendingPathComponent("antigravity", isDirectory: true)
        let cliRoot = dir.appendingPathComponent("antigravity-cli", isDirectory: true)
        let ideRoot = dir.appendingPathComponent("antigravity-ide", isDirectory: true)
        let acpRoot = dir.appendingPathComponent("antigravity-acp", isDirectory: true)
        let cacheURL = dir.appendingPathComponent("cache/usage-cache.sqlite", isDirectory: false)

        // Write Path B JSONL transcripts across all 4 client surfaces (including USER_INPUT Model Selection inheritance on CLI).
        let surfacesAndRoots: [(root: URL, convID: String, expectedSurface: UsageClientSurface, inheritModel: Bool)] = [
            (desktopRoot, "conv-desktop-jsonl", .antigravity, false),
            (cliRoot, "conv-cli-jsonl", .antigravityCLI, true),
            (ideRoot, "conv-ide-jsonl", .antigravityIDE, false),
            (acpRoot, "conv-acp-jsonl", .antigravityACP, false)
        ]

        for item in surfacesAndRoots {
            let transcriptURL = item.root
                .appendingPathComponent("brain/\(item.convID)/.system_generated/logs/transcript_full.jsonl", isDirectory: false)
            try FileManager.default.createDirectory(
                at: transcriptURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            var lines: [String] = []
            if item.inheritModel {
                lines.append(#"{"step_index":0,"type":"USER_INPUT","status":"DONE","content":"User changed setting `Model Selection` from Gemini 4 Argon (High) to Claude Opus 4.6 (High)."}"#)
                lines.append(#"{"step_index":1,"type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-03T08:00:00Z","input_tokens":3200,"output_tokens":640,"thinking_tokens":200,"cache_read_tokens":14000}"#)
            } else {
                lines.append(#"{"step_index":1,"type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-03T08:05:00Z","model":"gemini-4-neon-high","input_tokens":2400,"output_tokens":480,"cache_read_tokens":10000}"#)
            }
            try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: transcriptURL)
        }

        // Create 2 active WAL conversation_summaries.db files (desktopRoot + cliRoot) and lock BOTH exclusively before cold start!
        let desktopSummaryURL = desktopRoot.appendingPathComponent("conversation_summaries.db", isDirectory: false)
        let cliSummaryURL = cliRoot.appendingPathComponent("conversation_summaries.db", isDirectory: false)

        let desktopWriter = try #require(
            try Self.createConversationSummariesDB(
                at: desktopSummaryURL,
                walMode: true,
                rows: [
                    (
                        id: "conv-desktop-jsonl",
                        title: "Desktop JSONL Session",
                        workspaceURIs: #"["file:///workspace/DesktopRepo"]"#,
                        parentID: nil,
                        nestingDepth: 0,
                        agentName: nil,
                        lastModifiedTime: "2026-12-03T08:05:00Z",
                        appDataDir: "antigravity"
                    )
                ]
            )
        )
        defer {
            _ = try? Self.execSQL(desktopWriter, "PRAGMA locking_mode=NORMAL; SELECT 1 FROM conversation_summaries LIMIT 1;")
            sqlite3_close(desktopWriter)
        }

        let cliWriter = try #require(
            try Self.createConversationSummariesDB(
                at: cliSummaryURL,
                walMode: true,
                rows: [
                    (
                        id: "conv-cli-jsonl",
                        title: "CLI JSONL Session",
                        workspaceURIs: #"["file:///workspace/CLIRepo"]"#,
                        parentID: nil,
                        nestingDepth: 0,
                        agentName: nil,
                        lastModifiedTime: "2026-12-03T08:00:00Z",
                        appDataDir: "antigravity-cli"
                    )
                ]
            )
        )
        defer {
            _ = try? Self.execSQL(cliWriter, "PRAGMA locking_mode=NORMAL; SELECT 1 FROM conversation_summaries LIMIT 1;")
            sqlite3_close(cliWriter)
        }

        try Self.execSQL(desktopWriter, "PRAGMA locking_mode=EXCLUSIVE; BEGIN EXCLUSIVE;")
        try Self.execSQL(
            desktopWriter,
            "UPDATE conversation_summaries SET title = 'Desktop Locked v1' WHERE conversation_id = 'conv-desktop-jsonl';"
        )
        try Self.execSQL(desktopWriter, "COMMIT;")

        try Self.execSQL(cliWriter, "PRAGMA locking_mode=EXCLUSIVE; BEGIN EXCLUSIVE;")
        try Self.execSQL(
            cliWriter,
            "UPDATE conversation_summaries SET title = 'CLI Locked v1' WHERE conversation_id = 'conv-cli-jsonl';"
        )
        try Self.execSQL(cliWriter, "COMMIT;")

        let collector = AntigravityUsageCollector(
            roots: [desktopRoot, cliRoot, ideRoot, acpRoot],
            cacheFileURL: cacheURL
        )

        // Pass 1 (Cold start, full return path): BOTH summary DBs are locked -> skippedBusySummaryDBs == 2,
        // while all 4 Path B JSONL transcripts still collect cleanly with real clientSurface and Fail-Closed timing!
        let coldBusy = try await collector.collect(now: Date(timeIntervalSince1970: 1_796_250_000))
        #expect(coldBusy.turns.count == 4)
        #expect(coldBusy.skippedBusyDatabases == 0)
        #expect(coldBusy.skippedBusySummaryDBs == 2)
        #expect(coldBusy.conversationMetadata.isEmpty)

        let turnsByConv = Dictionary(uniqueKeysWithValues: coldBusy.turns.map { ($0.conversationID, $0) })
        for item in surfacesAndRoots {
            let turn = try #require(turnsByConv[item.convID])
            #expect(turn.source == .transcriptJSONL)
            #expect(turn.clientSurface == item.expectedSurface)
            #expect(turn.ttftMs == nil)
            #expect(turn.streamingMs == nil)
            #expect(turn.hasNativeTiming == false)
            #expect(turn.responseID == nil)
        }
        #expect(turnsByConv["conv-cli-jsonl"]?.rawModelID == "Claude Opus 4.6 (High)")

        // Pass 2: Release ONLY desktopRoot summary lock -> skippedBusySummaryDBs drops to 1, desktop metadata recovers!
        try Self.execSQL(desktopWriter, "PRAGMA locking_mode=NORMAL; SELECT count(*) FROM conversation_summaries;")
        let partialRelease = try await collector.collect(now: Date(timeIntervalSince1970: 1_796_250_060))
        #expect(partialRelease.skippedBusySummaryDBs == 1)
        #expect(partialRelease.conversationMetadata.count == 1)
        #expect(partialRelease.conversationMetadata["conv-desktop-jsonl"]?.title == "Desktop Locked v1")

        // Pass 3: Release cliRoot summary lock -> skippedBusySummaryDBs drops to 0, both metadata entries present!
        try Self.execSQL(cliWriter, "PRAGMA locking_mode=NORMAL; SELECT count(*) FROM conversation_summaries;")
        let fullRelease = try await collector.collect(now: Date(timeIntervalSince1970: 1_796_250_120))
        #expect(fullRelease.skippedBusySummaryDBs == 0)
        #expect(fullRelease.conversationMetadata.count == 2)
        #expect(fullRelease.conversationMetadata["conv-cli-jsonl"]?.title == "CLI Locked v1")

        // Pass 4 (Warm snapshot reuse fast-path): Re-lock cliWriter with PRAGMA locking_mode=EXCLUSIVE + COMMIT
        // so -wal grows on disk (invalidating fingerprint cache) while keeping EXCLUSIVE lock held ->
        // hits `canReuseDeduplicatedSnapshot` fast-path return AND still surfaces skippedBusySummaryDBs == 1
        // while preserving previously cached metadata!
        try Self.execSQL(cliWriter, "PRAGMA locking_mode=EXCLUSIVE; BEGIN EXCLUSIVE;")
        try Self.execSQL(
            cliWriter,
            "UPDATE conversation_summaries SET title = 'CLI Locked v2' WHERE conversation_id = 'conv-cli-jsonl';"
        )
        try Self.execSQL(cliWriter, "COMMIT;")

        let warmBusy = try await collector.collect(now: Date(timeIntervalSince1970: 1_796_250_180))
        #expect(warmBusy.skippedBusySummaryDBs == 1)
        #expect(warmBusy.conversationMetadata["conv-cli-jsonl"]?.title == "CLI Locked v1")
        #expect(warmBusy.contentRevision == fullRelease.contentRevision)

        // Pass 5: Brand-new collector hydrating from SQLite cache preserves Path B clientSurface & Fail-Closed timing,
        // and also observes the active EXCLUSIVE lock on cliSummaryURL (`skippedBusySummaryDBs == 1`).
        let reloadedCollector = AntigravityUsageCollector(
            roots: [desktopRoot, cliRoot, ideRoot, acpRoot],
            cacheFileURL: cacheURL
        )
        let reloaded = try await reloadedCollector.collect(now: Date(timeIntervalSince1970: 1_796_250_240))
        #expect(reloaded.turns.count == 4)
        #expect(reloaded.skippedBusySummaryDBs == 1)
        let reloadedByConv = Dictionary(uniqueKeysWithValues: reloaded.turns.map { ($0.conversationID, $0) })
        for item in surfacesAndRoots {
            let turn = try #require(reloadedByConv[item.convID])
            #expect(turn.source == .transcriptJSONL)
            #expect(turn.clientSurface == item.expectedSurface)
            #expect(turn.ttftMs == nil)
            #expect(turn.streamingMs == nil)
            #expect(turn.hasNativeTiming == false)
            #expect(turn.responseID == nil)
        }

        // Release exclusive lock cleanly before teardown and verify CLI Locked v2 is observed.
        try Self.execSQL(cliWriter, "PRAGMA locking_mode=NORMAL; SELECT 1 FROM conversation_summaries LIMIT 1;")
        let afterFinalUnlock = try await reloadedCollector.collect(now: Date(timeIntervalSince1970: 1_796_250_300))
        #expect(afterFinalUnlock.skippedBusySummaryDBs == 0)
        #expect(afterFinalUnlock.conversationMetadata["conv-cli-jsonl"]?.title == "CLI Locked v2")
    }
}

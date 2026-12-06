import Darwin
import Foundation
import HimalayaCore
import HimalayaInfra
import SQLite3
import Testing

@Suite("UsagePhase1Optimization: SQLite WAL Cache, Incremental Cursors & Fault Isolation")
struct UsagePhase1OptimizationTests {

    // MARK: - Isolated Temp Directory, Protobuf & SQLite Helpers

    private static let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private final class AsyncLatch: @unchecked Sendable {
        private let lock = NSLock()
        private var signaled = false
        private var continuations: [CheckedContinuation<Void, Never>] = []

        func signal() {
            let toResume: [CheckedContinuation<Void, Never>] = lock.withLock {
                guard !signaled else { return [] }
                signaled = true
                let pending = continuations
                continuations.removeAll()
                return pending
            }
            for continuation in toResume {
                continuation.resume()
            }
        }

        func wait() async {
            await withCheckedContinuation { continuation in
                let shouldResumeImmediately: Bool = lock.withLock {
                    if signaled {
                        return true
                    }
                    continuations.append(continuation)
                    return false
                }
                if shouldResumeImmediately {
                    continuation.resume()
                }
            }
        }
    }

    private final class ThreadSafeBox<Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: Value

        init(_ initialValue: Value) {
            self.storage = initialValue
        }

        func set(_ value: Value) {
            lock.withLock { storage = value }
        }

        func get() -> Value {
            lock.withLock { storage }
        }
    }

    private static func makeTempDir(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-usage-phase1-\(label)-\(UUID().uuidString)", isDirectory: true)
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
            throw NSError(domain: "UsagePhase1OptimizationTests", code: Int(rc))
        }
        return handle
    }

    private static func execSQL(_ db: OpaquePointer, _ sql: String) throws {
        var errMsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errMsg)
        if rc != SQLITE_OK {
            let detail = errMsg.map { String(cString: $0) } ?? "SQLite error \(rc)"
            if let errMsg { sqlite3_free(errMsg) }
            throw NSError(
                domain: "UsagePhase1OptimizationTests",
                code: Int(rc),
                userInfo: [NSLocalizedDescriptionKey: detail]
            )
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
            throw NSError(domain: "UsagePhase1OptimizationTests", code: 1)
        }
        sqlite3_bind_int64(stmt, 1, idx)
        sqlite3_bind_int64(stmt, 2, stepType)
        sqlite3_bind_int64(stmt, 3, status)
        let rc: Int32 = metadata.withUnsafeBytes { raw in
            sqlite3_bind_blob(stmt, 4, raw.baseAddress, Int32(metadata.count), sqliteTransient)
            return sqlite3_step(stmt)
        }
        guard rc == SQLITE_DONE else {
            throw NSError(domain: "UsagePhase1OptimizationTests", code: Int(rc))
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
            throw NSError(domain: "UsagePhase1OptimizationTests", code: 2)
        }
        sqlite3_bind_int64(stmt, 1, idx)
        let rc: Int32 = data.withUnsafeBytes { raw in
            sqlite3_bind_blob(stmt, 2, raw.baseAddress, Int32(data.count), sqliteTransient)
            sqlite3_bind_int64(stmt, 3, Int64(data.count))
            return sqlite3_step(stmt)
        }
        guard rc == SQLITE_DONE else {
            throw NSError(domain: "UsagePhase1OptimizationTests", code: Int(rc))
        }
    }

    private static func fileSizeIfExists(at path: String) -> Int64 {
        var st = stat()
        guard lstat(path, &st) == 0 else { return 0 }
        return Int64(st.st_size)
    }

    private static func fileModeBits(at path: String) throws -> mode_t {
        var st = stat()
        guard lstat(path, &st) == 0 else {
            throw NSError(domain: "UsagePhase1OptimizationTests", code: Int(errno))
        }
        return st.st_mode & 0o777
    }

    private static func readCacheSchemaVersion(at cacheURL: URL) throws -> String? {
        var db: OpaquePointer?
        guard sqlite3_open_v2(cacheURL.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
            if let db { _ = sqlite3_close(db) }
            throw NSError(domain: "UsagePhase1OptimizationTests", code: 3)
        }
        defer { _ = sqlite3_close(db) }

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(
            db,
            "SELECT value FROM cache_meta WHERE key = 'schema_version'",
            -1,
            &stmt,
            nil
        ) == SQLITE_OK, let stmt else {
            throw NSError(domain: "UsagePhase1OptimizationTests", code: 4)
        }
        defer { _ = sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return sqlite3_column_text(stmt, 0).map { String(cString: $0) }
    }

    private static func appendBytesInPlace(_ string: String, to url: URL) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(string.utf8))
    }

    private static func createSingleTurnDB(
        at url: URL,
        epochSeconds: Int64 = 1_796_200_000,
        stepIdx: Int64 = 1,
        model: String = "gemini-4-neon",
        inputTokens: Int64 = 10_000,
        outputTokens: Int64 = 800,
        walMode: Bool = false
    ) throws {
        let db = try openWritableDB(at: url)
        defer { _ = sqlite3_close(db) }
        try createAntigravitySchema(db)
        if walMode {
            try execSQL(db, "PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0;")
        }
        try insertStep(
            db,
            idx: stepIdx,
            stepType: 15,
            status: 3,
            metadata: makeStepMetadataBlob(epochSeconds: epochSeconds, generationIndex: 0, omitZeroTag3: true)
        )
        try insertGenMetadata(
            db,
            idx: 0,
            data: makeGenMetadataBlob(
                canonicalModel: model,
                inputTokens: inputTokens,
                outputTokens: outputTokens,
                cacheReadTokens: 40_000
            )
        )
    }

    // MARK: - 1. SQLite WAL Cache Contract, Security & 100x Disk I/O Benchmark

    @Test("SQLite cache schema v5, default URL filename, WAL format, and 0o600 permissions")
    func sqliteCacheSchemaPermissionsAndDefaultURL() async throws {
        #expect(AntigravityUsageCollector.cacheSchemaVersion == 5)
        #expect(AntigravityUsageCollector.defaultCacheFileURL().lastPathComponent == "usage-cache.sqlite")

        let dir = try Self.makeTempDir("cache-contract")
        defer { try? FileManager.default.removeItem(at: dir) }

        let root = dir.appendingPathComponent("agy-root", isDirectory: true)
        let dbURL = root.appendingPathComponent("conversations/conv-perm.db", isDirectory: false)
        let cacheURL = dir.appendingPathComponent("cache/usage-cache.sqlite", isDirectory: false)

        let db = try Self.openWritableDB(at: dbURL)
        defer { _ = sqlite3_close(db) }
        try Self.createAntigravitySchema(db)
        try Self.execSQL(db, "PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0;")
        try Self.insertStep(
            db,
            idx: 1,
            stepType: 15,
            status: 3,
            metadata: Self.makeStepMetadataBlob(epochSeconds: 1_796_200_000, generationIndex: 0, omitZeroTag3: true)
        )
        try Self.insertGenMetadata(
            db,
            idx: 0,
            data: Self.makeGenMetadataBlob(canonicalModel: "gemini-4-neon", inputTokens: 10_000, outputTokens: 800)
        )

        let collector = AntigravityUsageCollector(roots: [root], cacheFileURL: cacheURL)
        let first = try await collector.collect()
        #expect(first.turns.count == 1)
        #expect(first.scannedDatabases == 1)

        // Verify SQLite magic header, schema_version == "5", and strict 0o600 file permissions.
        let header = try Data(contentsOf: cacheURL).prefix(16)
        #expect(header == Data("SQLite format 3\0".utf8))
        #expect(try Self.readCacheSchemaVersion(at: cacheURL) == "5")
        #expect(try Self.fileModeBits(at: cacheURL.path) == 0o600)

        // Trigger a 2nd incremental WAL cache write so -wal is guaranteed non-empty on disk (anti-false-green!).
        try Self.insertStep(
            db,
            idx: 2,
            stepType: 15,
            status: 3,
            metadata: Self.makeStepMetadataBlob(epochSeconds: 1_796_200_060, generationIndex: 1)
        )
        try Self.insertGenMetadata(
            db,
            idx: 1,
            data: Self.makeGenMetadataBlob(canonicalModel: "gemini-4-neon", inputTokens: 11_000, outputTokens: 900)
        )
        let second = try await collector.collect()
        #expect(second.turns.count == 2)
        #expect(second.incrementalDatabaseReads >= 1)

        let walPath = cacheURL.path + "-wal"
        #expect(FileManager.default.fileExists(atPath: walPath), "Expected live -wal sidecar after incremental cache delta")
        #expect(try Self.fileModeBits(at: walPath) == 0o600)

        let shmPath = cacheURL.path + "-shm"
        if FileManager.default.fileExists(atPath: shmPath) {
            #expect(try Self.fileModeBits(at: shmPath) == 0o600)
        }
    }

    @Test("SQLite cache rejects symlinks (main, -wal, -shm) and FIFOs with storageCorrupted without hanging")
    func sqliteCacheRejectsSymlinksAndFIFOs() async throws {
        let dir = try Self.makeTempDir("cache-security")
        defer { try? FileManager.default.removeItem(at: dir) }

        let root = dir.appendingPathComponent("agy-root", isDirectory: true)
        let dbURL = root.appendingPathComponent("conversations/conv-sec.db", isDirectory: false)
        try Self.createSingleTurnDB(at: dbURL)

        let decoy = dir.appendingPathComponent("decoy.sqlite", isDirectory: false)
        try Data("decoy".utf8).write(to: decoy)

        // 1. Symlink at main cache path
        let symlinkMain = dir.appendingPathComponent("symlink-main.sqlite", isDirectory: false)
        try FileManager.default.createSymbolicLink(at: symlinkMain, withDestinationURL: decoy)
        do {
            let collector = AntigravityUsageCollector(roots: [root], cacheFileURL: symlinkMain)
            _ = try await collector.collect()
            Issue.record("Expected symlink at main cache path to throw storageCorrupted")
        } catch let error as AntigravityUsageCollectorError {
            guard case .storageCorrupted = error else {
                Issue.record("Expected .storageCorrupted for symlink main cache, got \(error)")
                return
            }
        }

        // 2. Symlink at -wal sidecar
        let walPoisonBase = dir.appendingPathComponent("wal-poison.sqlite", isDirectory: false)
        let walSymlink = URL(fileURLWithPath: walPoisonBase.path + "-wal")
        try FileManager.default.createSymbolicLink(at: walSymlink, withDestinationURL: decoy)
        do {
            let collector = AntigravityUsageCollector(roots: [root], cacheFileURL: walPoisonBase)
            _ = try await collector.collect()
            Issue.record("Expected symlink at -wal cache sidecar to throw storageCorrupted")
        } catch let error as AntigravityUsageCollectorError {
            guard case .storageCorrupted = error else {
                Issue.record("Expected .storageCorrupted for symlink -wal sidecar, got \(error)")
                return
            }
        }

        // 3. Symlink at -shm sidecar
        let shmPoisonBase = dir.appendingPathComponent("shm-poison.sqlite", isDirectory: false)
        let shmSymlink = URL(fileURLWithPath: shmPoisonBase.path + "-shm")
        try FileManager.default.createSymbolicLink(at: shmSymlink, withDestinationURL: decoy)
        do {
            let collector = AntigravityUsageCollector(roots: [root], cacheFileURL: shmPoisonBase)
            _ = try await collector.collect()
            Issue.record("Expected symlink at -shm cache sidecar to throw storageCorrupted")
        } catch let error as AntigravityUsageCollectorError {
            guard case .storageCorrupted = error else {
                Issue.record("Expected .storageCorrupted for symlink -shm sidecar, got \(error)")
                return
            }
        }

        // 4. FIFO at cache path MUST throw storageCorrupted immediately without blocking on open()
        let fifoPath = dir.appendingPathComponent("cache-fifo.sqlite", isDirectory: false)
        #expect(mkfifo(fifoPath.path, 0o600) == 0)
        let start = ContinuousClock.now
        do {
            let collector = AntigravityUsageCollector(roots: [root], cacheFileURL: fifoPath)
            _ = try await collector.collect()
            Issue.record("Expected FIFO at cache path to throw storageCorrupted")
        } catch let error as AntigravityUsageCollectorError {
            let elapsed = start.duration(to: .now)
            #expect(elapsed < .seconds(5), "FIFO rejection should fail promptly, took \(elapsed)")
            guard case .storageCorrupted = error else {
                Issue.record("Expected .storageCorrupted for FIFO cache path, got \(error)")
                return
            }
        }
    }

    @Test("SQLite cache migrates legacy valid/invalid JSON and recovers corrupted SQLite bytes cleanly")
    func sqliteCacheMigratesLegacyJSONAndRecoversCorruptedBytes() async throws {
        let dir = try Self.makeTempDir("cache-recovery")
        defer { try? FileManager.default.removeItem(at: dir) }

        let root = dir.appendingPathComponent("agy-root", isDirectory: true)
        let dbURL = root.appendingPathComponent("conversations/conv-recover.db", isDirectory: false)
        try Self.createSingleTurnDB(at: dbURL, inputTokens: 12_345, outputTokens: 678)

        let payloads: [(label: String, bytes: Data)] = [
            ("valid-legacy-json", Data(#"{"schemaVersion":4,"databases":{},"transcripts":{}}"#.utf8)),
            ("invalid-legacy-json", Data("{not valid json at all".utf8)),
            ("corrupted-sqlite", Data("SQLite format 3\0".utf8) + Data(repeating: 0xAB, count: 4_096))
        ]

        for (label, bytes) in payloads {
            let cacheURL = dir.appendingPathComponent("cache-\(label).sqlite", isDirectory: false)
            try bytes.write(to: cacheURL)

            let collector = AntigravityUsageCollector(roots: [root], cacheFileURL: cacheURL)
            let first = try await collector.collect()
            #expect(first.turns.count == 1, "Failed recovery for \(label)")
            #expect(first.turns[0].inputTokens == 12_345)
            #expect(first.turns[0].outputTokens == 678)

            // File must now be a valid schema v5 SQLite cache.
            let header = try Data(contentsOf: cacheURL).prefix(16)
            #expect(header == Data("SQLite format 3\0".utf8), "Expected rebuilt SQLite header for \(label)")
            #expect(try Self.readCacheSchemaVersion(at: cacheURL) == "5")

            // Fresh collector reading the rebuilt cache MUST get a 100% cache hit.
            let warmCollector = AntigravityUsageCollector(roots: [root], cacheFileURL: cacheURL)
            let warm = try await warmCollector.collect()
            #expect(warm.scannedDatabases == 0, "Expected warm cache hit after rebuilding \(label)")
            #expect(warm.cacheHits == 1)
            #expect(warm.turns == first.turns)
        }
    }

    @Test("Real 100x Disk I/O Benchmark: incremental SQLite WAL delta is >50x-100x smaller than full JSON cache rewrite and matches uncached ground truth")
    func sqliteCacheIncrementalWrite100xIOBenchmark() async throws {
        let dir = try Self.makeTempDir("benchmark-100x")
        defer { try? FileManager.default.removeItem(at: dir) }

        let root = dir.appendingPathComponent("agy-root", isDirectory: true)
        let convDir = root.appendingPathComponent("conversations", isDirectory: true)
        try FileManager.default.createDirectory(at: convDir, withIntermediateDirectories: true)
        let cacheURL = dir.appendingPathComponent("cache/usage-cache.sqlite", isDirectory: false)

        // Create 130 realistic historical DBs (25 turns each = 3,250 turns) + 1 active WAL DB (2 turns).
        let historicalDBCount = 130
        let turnsPerHistoricalDB = 25
        let baseEpoch: Int64 = 1_796_000_000

        for dbIdx in 0..<historicalDBCount {
            let dbName = String(
                format: "conv-bench-%03d-11111111-2222-3333-4444-%012d.db",
                dbIdx,
                dbIdx
            )
            let dbURL = convDir.appendingPathComponent(dbName, isDirectory: false)
            let db = try Self.openWritableDB(at: dbURL)
            defer { _ = sqlite3_close(db) }
            try Self.execSQL(db, "PRAGMA synchronous=OFF; BEGIN;")
            try Self.createAntigravitySchema(db)
            for turnIdx in 0..<turnsPerHistoricalDB {
                let stepIdx = Int64(turnIdx + 1)
                let genIdx = Int64(turnIdx)
                try Self.insertStep(
                    db,
                    idx: stepIdx,
                    stepType: 15,
                    status: 3,
                    metadata: Self.makeStepMetadataBlob(
                        epochSeconds: baseEpoch + Int64(dbIdx * 1000 + turnIdx * 15),
                        generationIndex: Int(genIdx),
                        omitZeroTag3: turnIdx == 0
                    )
                )
                try Self.insertGenMetadata(
                    db,
                    idx: genIdx,
                    data: Self.makeGenMetadataBlob(
                        canonicalModel: turnIdx.isMultiple(of: 2)
                            ? "gemini-4-neon-experimental-high"
                            : "claude-opus-5-5-extended-thinking",
                        displayLabel: turnIdx.isMultiple(of: 2)
                            ? "Gemini 4 Neon Experimental (High)"
                            : "Claude Opus 5.5 Extended Thinking",
                        ttftMs: 900 + Int64(turnIdx * 25),
                        streamingMs: 3_200 + Int64(turnIdx * 110),
                        inputTokens: 12_000 + Int64(dbIdx * 100 + turnIdx * 50),
                        outputTokens: 900 + Int64(turnIdx * 35),
                        cacheWriteTokens: turnIdx.isMultiple(of: 3) ? 4_000 : 0,
                        cacheReadTokens: 75_000 + Int64(turnIdx * 1_000),
                        thinkingTokens: 450 + Int64(turnIdx * 20),
                        responseOutputTokens: 450 + Int64(turnIdx * 15),
                        responseId: "resp-\(dbIdx)-\(turnIdx)-abcdef123456"
                    )
                )
            }
            try Self.execSQL(db, "COMMIT;")
        }

        // Active WAL DB starting with 2 turns
        let activeDBURL = convDir.appendingPathComponent("conv-active-live-session.db", isDirectory: false)
        let activeDB = try Self.openWritableDB(at: activeDBURL)
        defer { _ = sqlite3_close(activeDB) }
        try Self.createAntigravitySchema(activeDB)
        try Self.execSQL(activeDB, "PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0;")
        for turnIdx in 0..<2 {
            try Self.insertStep(
                activeDB,
                idx: Int64(turnIdx + 1),
                stepType: 15,
                status: 3,
                metadata: Self.makeStepMetadataBlob(
                    epochSeconds: baseEpoch + 900_000 + Int64(turnIdx * 30),
                    generationIndex: turnIdx,
                    omitZeroTag3: turnIdx == 0
                )
            )
            try Self.insertGenMetadata(
                activeDB,
                idx: Int64(turnIdx),
                data: Self.makeGenMetadataBlob(
                    canonicalModel: "gemini-4-neon-experimental-high",
                    displayLabel: "Gemini 4 Neon Experimental (High)",
                    inputTokens: 18_000 + Int64(turnIdx * 500),
                    outputTokens: 1_100 + Int64(turnIdx * 100),
                    cacheReadTokens: 90_000,
                    responseId: "resp-active-\(turnIdx)"
                )
            )
        }

        let totalDBCount = historicalDBCount + 1
        let expectedColdTurns = historicalDBCount * turnsPerHistoricalDB + 2

        let collector = AntigravityUsageCollector(roots: [root], cacheFileURL: cacheURL)
        let cold = try await collector.collect()
        #expect(cold.scannedDatabases == totalDBCount)
        #expect(cold.cacheHits == 0)
        #expect(cold.turns.count == expectedColdTurns)

        // Baseline: full JSON serialized size of all turns (minimum lower bound of legacy v4 full-file rewrite)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let fullJSONBytes = Int64(try encoder.encode(cold.turns).count)
        #expect(fullJSONBytes > 1_500_000, "Expected realistic >1.5 MB full JSON cache baseline, got \(fullJSONBytes)")

        let walPath = cacheURL.path + "-wal"
        let walSizeBefore = Self.fileSizeIfExists(at: walPath)
        let mainSizeBefore = Self.fileSizeIfExists(at: cacheURL.path)

        // Append 1 new turn to the single active WAL conversation DB
        try Self.insertStep(
            activeDB,
            idx: 3,
            stepType: 15,
            status: 3,
            metadata: Self.makeStepMetadataBlob(
                epochSeconds: baseEpoch + 900_120,
                generationIndex: 2
            )
        )
        try Self.insertGenMetadata(
            activeDB,
            idx: 2,
            data: Self.makeGenMetadataBlob(
                canonicalModel: "gemini-4-neon-experimental-high",
                displayLabel: "Gemini 4 Neon Experimental (High)",
                inputTokens: 21_000,
                outputTokens: 1_400,
                cacheReadTokens: 96_000,
                responseId: "resp-active-2"
            )
        )

        let incremental = try await collector.collect()
        #expect(incremental.turns.count == expectedColdTurns + 1)
        #expect(incremental.cacheHits == historicalDBCount)
        #expect(incremental.incrementalDatabaseReads >= 1)

        let walSizeAfter = Self.fileSizeIfExists(at: walPath)
        let mainSizeAfter = Self.fileSizeIfExists(at: cacheURL.path)
        let walDeltaBytes = walSizeAfter - walSizeBefore
        let totalDiskDeltaBytes = walDeltaBytes + max(0, mainSizeAfter - mainSizeBefore)

        // Anti-false-green: prove real bytes were written to WAL AND strictly >50x smaller than full JSON rewrite!
        // (At ~1.74 MB fixture size this achieves ~70x+ even with a B-tree page split, scaling to >400x on real 11+ MB caches.)
        #expect(walDeltaBytes > 0, "Expected non-zero incremental WAL write, got \(walDeltaBytes)")
        #expect(
            totalDiskDeltaBytes * 50 < fullJSONBytes,
            "Expected >50x I/O reduction: incremental delta=\(totalDiskDeltaBytes)B vs fullJSON=\(fullJSONBytes)B"
        )

        // Ground truth verification: fresh warm collector hydrated from SQLite cache MUST match fresh uncached collector 100%!
        let warmCollector = AntigravityUsageCollector(roots: [root], cacheFileURL: cacheURL)
        let warm = try await warmCollector.collect()
        #expect(warm.scannedDatabases == 0)
        #expect(warm.cacheHits == totalDBCount)

        let uncachedCollector = AntigravityUsageCollector(roots: [root], cacheFileURL: nil)
        let groundTruth = try await uncachedCollector.collect()
        #expect(groundTruth.turns.count == expectedColdTurns + 1)
        #expect(warm.turns == groundTruth.turns)
        #expect(incremental.turns == groundTruth.turns)
    }

    // MARK: - 2. Path A High-Water Cursor Exact Equivalence & Fallbacks

    @Test("Path A high-water cursor handles sequential append and shared older generationIndex with exact uncached equivalence")
    func pathAHighWaterCursorAppendAndSharedGenerationIndex() async throws {
        let dir = try Self.makeTempDir("patha-cursor-append")
        defer { try? FileManager.default.removeItem(at: dir) }

        let root = dir.appendingPathComponent("agy-root", isDirectory: true)
        let dbURL = root.appendingPathComponent("conversations/conv-cursor.db", isDirectory: false)
        let cacheURL = dir.appendingPathComponent("cache/usage-cache.sqlite", isDirectory: false)

        let db = try Self.openWritableDB(at: dbURL)
        defer { _ = sqlite3_close(db) }
        try Self.createAntigravitySchema(db)
        try Self.execSQL(db, "PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0;")

        // Pass 1: 3 completed steps (idx 1, 2, 3 -> gen 0, 1, 2)
        for i in 0..<3 {
            try Self.insertStep(
                db,
                idx: Int64(i + 1),
                stepType: 15,
                status: 3,
                metadata: Self.makeStepMetadataBlob(
                    epochSeconds: 1_796_300_000 + Int64(i * 60),
                    generationIndex: i,
                    omitZeroTag3: i == 0
                )
            )
            try Self.insertGenMetadata(
                db,
                idx: Int64(i),
                data: Self.makeGenMetadataBlob(
                    canonicalModel: i == 0 ? "gemini-4-neon" : "claude-opus-5-5",
                    inputTokens: Int64((i + 1) * 10_000),
                    outputTokens: Int64((i + 1) * 500),
                    cacheReadTokens: Int64((i + 1) * 20_000),
                    responseId: "resp-\(i)"
                )
            )
        }

        let collector = AntigravityUsageCollector(roots: [root], cacheFileURL: cacheURL)
        let pass1 = try await collector.collect()
        #expect(pass1.turns.count == 3)
        #expect(pass1.incrementalDatabaseReads == 0)

        // Pass 2: Append 2 new steps (idx 4, 5 -> gen 3, 4)
        for i in 3..<5 {
            try Self.insertStep(
                db,
                idx: Int64(i + 1),
                stepType: 15,
                status: 3,
                metadata: Self.makeStepMetadataBlob(
                    epochSeconds: 1_796_300_000 + Int64(i * 60),
                    generationIndex: i
                )
            )
            try Self.insertGenMetadata(
                db,
                idx: Int64(i),
                data: Self.makeGenMetadataBlob(
                    canonicalModel: "gemini-4-hydrogen",
                    inputTokens: Int64((i + 1) * 10_000),
                    outputTokens: Int64((i + 1) * 500),
                    cacheReadTokens: Int64((i + 1) * 20_000),
                    responseId: "resp-\(i)"
                )
            )
        }

        let pass2 = try await collector.collect()
        #expect(pass2.incrementalDatabaseReads >= 1)
        #expect(pass2.turns.count == 5)
        let truth2 = try await AntigravityUsageCollector(roots: [root], cacheFileURL: nil).collect()
        #expect(pass2.turns == truth2.turns)

        // Pass 3: Append step idx=6 referencing OLDER gen_metadata.idx = 0 (shared generationIndex!)
        try Self.insertStep(
            db,
            idx: 6,
            stepType: 15,
            status: 3,
            metadata: Self.makeStepMetadataBlob(
                epochSeconds: 1_796_300_600,
                generationIndex: 0,
                omitZeroTag3: true
            )
        )

        let pass3 = try await collector.collect()
        #expect(pass3.incrementalDatabaseReads >= 1)
        #expect(pass3.turns.count == 6)
        let step6 = try #require(pass3.turns.first { $0.stepIndex == 6 })
        #expect(step6.rawModelID == "gemini-4-neon")
        #expect(step6.inputTokens == 10_000)
        #expect(step6.outputTokens == 500)

        let truth3 = try await AntigravityUsageCollector(roots: [root], cacheFileURL: nil).collect()
        #expect(pass3.turns == truth3.turns)

        // Pass 4: Append 520 new steps/gens (> 500 chunk boundary) to exercise multi-chunk copyOutSelectedGenMetadata!
        try Self.execSQL(db, "BEGIN;")
        for offset in 0..<520 {
            let stepIdx = Int64(7 + offset)
            let genIdx = Int64(5 + offset)
            try Self.insertStep(
                db,
                idx: stepIdx,
                stepType: 15,
                status: 3,
                metadata: Self.makeStepMetadataBlob(
                    epochSeconds: 1_796_301_000 + Int64(offset * 5),
                    generationIndex: Int(genIdx)
                )
            )
            try Self.insertGenMetadata(
                db,
                idx: genIdx,
                data: Self.makeGenMetadataBlob(
                    canonicalModel: offset.isMultiple(of: 2) ? "gemini-4-neon" : "claude-sonnet-4-6",
                    inputTokens: Int64(2_000 + offset * 10),
                    outputTokens: Int64(150 + offset),
                    cacheReadTokens: Int64(10_000 + offset * 50),
                    responseId: "resp-chunk-\(offset)"
                )
            )
        }
        try Self.execSQL(db, "COMMIT;")

        let pass4 = try await collector.collect()
        #expect(pass4.incrementalDatabaseReads >= 1)
        #expect(pass4.turns.count == 526)
        let truth4 = try await AntigravityUsageCollector(roots: [root], cacheFileURL: nil).collect()
        #expect(pass4.turns == truth4.turns)

        // Warm reload in a fresh collector matches ground truth too
        let warm = try await AntigravityUsageCollector(roots: [root], cacheFileURL: cacheURL).collect()
        #expect(warm.cacheHits == 1)
        #expect(warm.scannedDatabases == 0)
        #expect(warm.turns == truth4.turns)
    }

    @Test("Path A cursor falls back cleanly on delayed completion below maxStepIndex, row deletion, max-index shift, and preserves contentRevision on pure WAL noise")
    func pathAHighWaterCursorDelayedCompletionDeletionAndPureWALNoise() async throws {
        let dir = try Self.makeTempDir("patha-cursor-fallbacks")
        defer { try? FileManager.default.removeItem(at: dir) }

        let root = dir.appendingPathComponent("agy-root", isDirectory: true)
        let dbURL = root.appendingPathComponent("conversations/conv-fallback.db", isDirectory: false)
        let cacheURL = dir.appendingPathComponent("cache/usage-cache.sqlite", isDirectory: false)

        let db = try Self.openWritableDB(at: dbURL)
        defer { _ = sqlite3_close(db) }
        try Self.createAntigravitySchema(db)
        try Self.execSQL(db, "PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0;")

        // 1. Delayed completion (anti-false-negative):
        //    idx=2 starts in progress (status=2), idx=5 starts completed (status=3).
        try Self.insertStep(
            db,
            idx: 2,
            stepType: 15,
            status: 2,
            metadata: Self.makeStepMetadataBlob(epochSeconds: 1_796_310_000, generationIndex: 0, omitZeroTag3: true)
        )
        try Self.insertGenMetadata(
            db,
            idx: 0,
            data: Self.makeGenMetadataBlob(canonicalModel: "claude-sonnet-4-6", inputTokens: 7_777, outputTokens: 333)
        )
        try Self.insertStep(
            db,
            idx: 5,
            stepType: 15,
            status: 3,
            metadata: Self.makeStepMetadataBlob(epochSeconds: 1_796_310_060, generationIndex: 1)
        )
        try Self.insertGenMetadata(
            db,
            idx: 1,
            data: Self.makeGenMetadataBlob(canonicalModel: "gemini-4-neon", inputTokens: 11_111, outputTokens: 444)
        )

        let collector = AntigravityUsageCollector(roots: [root], cacheFileURL: cacheURL)
        let pass1 = try await collector.collect()
        #expect(pass1.turns.count == 1)
        #expect(pass1.turns[0].stepIndex == 5)

        // Transition idx=2 (below maxStepIndex=5!) from status=2 -> status=3
        try Self.execSQL(db, "UPDATE steps SET status = 3 WHERE idx = 2;")
        let pass2 = try await collector.collect()
        #expect(pass2.turns.count == 2)
        #expect(Set(pass2.turns.map(\.stepIndex)) == [2, 5])
        let delayedTurn = try #require(pass2.turns.first { $0.stepIndex == 2 })
        #expect(delayedTurn.inputTokens == 7_777)
        let truthAfterDelayed = try await AntigravityUsageCollector(roots: [root], cacheFileURL: nil).collect()
        #expect(pass2.turns == truthAfterDelayed.turns)

        // 2. Pure WAL touch with 0 new completed steps (non-15 step + status=2 step):
        //    MUST hit incremental fast-path, keep contentRevision identical, and keep turns identical!
        let revBeforeNoise = try #require(pass2.contentRevision)
        try Self.insertStep(
            db,
            idx: 6,
            stepType: 132,
            status: 3,
            metadata: Self.makeStepMetadataBlob(epochSeconds: 1_796_310_120, generationIndex: 1)
        )
        try Self.insertStep(
            db,
            idx: 7,
            stepType: 15,
            status: 2,
            metadata: Self.makeStepMetadataBlob(epochSeconds: 1_796_310_130, generationIndex: 1)
        )

        let pass3 = try await collector.collect()
        #expect(pass3.incrementalDatabaseReads >= 1)
        #expect(pass3.contentRevision == revBeforeNoise)
        #expect(pass3.turns == pass2.turns)

        // Follow-up collect with unchanged WAL must be a pure cache hit
        let pass4 = try await collector.collect()
        #expect(pass4.cacheHits == 1)
        #expect(pass4.scannedDatabases == 0)
        #expect(pass4.incrementalDatabaseReads == 0)
        #expect(pass4.contentRevision == revBeforeNoise)

        // 3. Same-count AND same-MAX(idx) delete+insert ({2, 5} -> {3, 5}):
        //    COUNT(*) == 2 and MAX(idx) == 5 are BOTH unchanged, so cursor MUST detect signature mismatch and fall back!
        try Self.execSQL(db, "DELETE FROM steps WHERE idx = 2;")
        try Self.insertGenMetadata(
            db,
            idx: 2,
            data: Self.makeGenMetadataBlob(canonicalModel: "gemini-4-hydrogen", inputTokens: 9_123, outputTokens: 512)
        )
        try Self.insertStep(
            db,
            idx: 3,
            stepType: 15,
            status: 3,
            metadata: Self.makeStepMetadataBlob(epochSeconds: 1_796_310_150, generationIndex: 2)
        )
        let pass4b = try await collector.collect()
        #expect(pass4b.turns.count == 2)
        #expect(Set(pass4b.turns.map(\.stepIndex)) == [3, 5])
        let replacedTurn = try #require(pass4b.turns.first { $0.stepIndex == 3 })
        #expect(replacedTurn.rawModelID == "gemini-4-hydrogen")
        #expect(replacedTurn.inputTokens == 9_123)
        let truthAfterReplace = try await AntigravityUsageCollector(roots: [root], cacheFileURL: nil).collect()
        #expect(pass4b.turns == truthAfterReplace.turns)

        // 4. Row deletion fallback: delete completed step idx=3 -> count drops 2 -> 1
        try Self.execSQL(db, "DELETE FROM steps WHERE idx = 3;")
        let pass5 = try await collector.collect()
        #expect(pass5.turns.count == 1)
        #expect(pass5.turns[0].stepIndex == 5)
        let truthAfterDelete = try await AntigravityUsageCollector(roots: [root], cacheFileURL: nil).collect()
        #expect(pass5.turns == truthAfterDelete.turns)

        // 5. Same completed count (1 == 1) but MAX(idx) shrinks (5 -> 4): must detect max mismatch and fall back!
        try Self.execSQL(db, "DELETE FROM steps WHERE idx = 5;")
        try Self.insertStep(
            db,
            idx: 4,
            stepType: 15,
            status: 3,
            metadata: Self.makeStepMetadataBlob(epochSeconds: 1_796_310_200, generationIndex: 0, omitZeroTag3: true)
        )
        let pass6 = try await collector.collect()
        #expect(pass6.turns.count == 1)
        #expect(pass6.turns[0].stepIndex == 4)
        #expect(pass6.turns[0].inputTokens == 7_777)
        let truthAfterShift = try await AntigravityUsageCollector(roots: [root], cacheFileURL: nil).collect()
        #expect(pass6.turns == truthAfterShift.turns)
    }

    // MARK: - 3. Path B JSONL Append-Only Byte Offset & Redundancy Pruning

    @Test("Path B JSONL append-only byte offset preserves USER_INPUT Model Selection inheritance across passes and handles partial trailing lines safely")
    func pathBIncrementalAppendModelInheritanceAndPartialTrailingLine() async throws {
        let dir = try Self.makeTempDir("pathb-append-inherit")
        defer { try? FileManager.default.removeItem(at: dir) }

        let root = dir.appendingPathComponent("agy-root", isDirectory: true)
        let logsDir = root.appendingPathComponent("brain/conv-stream/.system_generated/logs", isDirectory: true)
        try FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true)
        let transcriptURL = logsDir.appendingPathComponent("transcript_full.jsonl", isDirectory: false)
        let cacheURL = dir.appendingPathComponent("cache/usage-cache.sqlite", isDirectory: false)

        // Pass 1: USER_INPUT Model Selection + complete step 1 (no explicit model) + partial incomplete line for step 2 (no \n)
        let pass1Content =
            #"{"step_index":0,"type":"USER_INPUT","status":"DONE","content":"User changed setting `Model Selection` from Gemini 4 Argon (High) to Gemini 4 Carbon (Medium)."}"# + "\n"
            + #"{"step_index":1,"type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-03T10:00:00Z","input_tokens":1200,"output_tokens":200,"cache_read_tokens":4000}"# + "\n"
            + #"{"step_index":2,"type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-03T10:01:00Z","#
        try Data(pass1Content.utf8).write(to: transcriptURL)

        let collector = AntigravityUsageCollector(roots: [root], cacheFileURL: cacheURL)
        let pass1 = try await collector.collect()
        #expect(pass1.scannedTranscripts == 1)
        #expect(pass1.incrementalTranscriptReads == 0)
        #expect(pass1.turns.count == 1)
        #expect(pass1.turns[0].stepIndex == 1)
        #expect(pass1.turns[0].rawModelID == "Gemini 4 Carbon (Medium)")

        // Pass 2: Complete partial line 2 (in-place append!) + append complete line 3 WITHOUT trailing newline!
        //         Neither line 2 nor line 3 specifies `model` -> both MUST inherit "Gemini 4 Carbon (Medium)"!
        let pass2Append =
            #""input_tokens":2400,"output_tokens":310,"cache_read_tokens":8000}"# + "\n"
            + #"{"step_index":3,"type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-03T10:02:00Z","input_tokens":3600,"output_tokens":420,"cache_read_tokens":12000}"#
        try Self.appendBytesInPlace(pass2Append, to: transcriptURL)

        let pass2 = try await collector.collect()
        #expect(pass2.incrementalTranscriptReads >= 1)
        #expect(pass2.turns.count == 3)
        let byStep2 = Dictionary(uniqueKeysWithValues: pass2.turns.map { ($0.stepIndex, $0) })
        #expect(byStep2[1]?.rawModelID == "Gemini 4 Carbon (Medium)")
        #expect(byStep2[2]?.rawModelID == "Gemini 4 Carbon (Medium)")
        #expect(byStep2[2]?.inputTokens == 2_400)
        #expect(byStep2[3]?.rawModelID == "Gemini 4 Carbon (Medium)")
        #expect(byStep2[3]?.inputTokens == 3_600)

        let truth2 = try await AntigravityUsageCollector(roots: [root], cacheFileURL: nil).collect()
        #expect(pass2.turns == truth2.turns)

        // Pass 3: Close line 3 with \n + switch Model Selection + append step 4 (no explicit model) + UTF-8 tool line
        let pass3Append =
            "\n"
            + #"{"step_index":4,"type":"TOOL_CALL","status":"DONE","content":"多字节 UTF-8 日志 🚀 日本語テスト"}"# + "\n"
            + #"{"step_index":5,"type":"USER_INPUT","status":"DONE","content":"User changed setting `Model Selection` from Gemini 4 Carbon (Medium) to Claude Opus 5.5 (High)."}"# + "\n"
            + #"{"step_index":6,"type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-03T10:03:00Z","input_tokens":4800,"output_tokens":530,"cache_read_tokens":16000}"# + "\n"
        try Self.appendBytesInPlace(pass3Append, to: transcriptURL)

        let pass3 = try await collector.collect()
        #expect(pass3.incrementalTranscriptReads >= 1)
        #expect(pass3.turns.count == 4)
        let byStep3 = Dictionary(uniqueKeysWithValues: pass3.turns.map { ($0.stepIndex, $0) })
        #expect(byStep3[1]?.rawModelID == "Gemini 4 Carbon (Medium)")
        #expect(byStep3[2]?.rawModelID == "Gemini 4 Carbon (Medium)")
        #expect(byStep3[3]?.rawModelID == "Gemini 4 Carbon (Medium)")
        #expect(byStep3[6]?.rawModelID == "Claude Opus 5.5 (High)")
        #expect(byStep3[6]?.inputTokens == 4_800)

        let truth3 = try await AntigravityUsageCollector(roots: [root], cacheFileURL: nil).collect()
        #expect(pass3.turns == truth3.turns)

        // Fresh collector hydrated from SQLite cache must match ground truth with a cache hit
        let warm = try await AntigravityUsageCollector(roots: [root], cacheFileURL: cacheURL).collect()
        #expect(warm.cacheHits == 1)
        #expect(warm.scannedTranscripts == 0)
        #expect(warm.turns == truth3.turns)
    }

    @Test("Path B handles file truncation, inode replacement, and Path A redundancy pruning recovery when Path A DB is deleted")
    func pathBTruncationInodeReplacementAndRedundancyPruningRecovery() async throws {
        let dir = try Self.makeTempDir("pathb-trunc-prune")
        defer { try? FileManager.default.removeItem(at: dir) }

        let root = dir.appendingPathComponent("agy-root", isDirectory: true)
        let cacheURL = dir.appendingPathComponent("cache/usage-cache.sqlite", isDirectory: false)

        // --- Part A: Truncation & Inode Replacement ---
        let truncDir = root.appendingPathComponent("brain/conv-trunc/.system_generated/logs", isDirectory: true)
        try FileManager.default.createDirectory(at: truncDir, withIntermediateDirectories: true)
        let truncURL = truncDir.appendingPathComponent("transcript_full.jsonl", isDirectory: false)

        let initialLines =
            #"{"step_index":1,"type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-03T11:00:00Z","model":"gemini-4-neon","input_tokens":1000,"output_tokens":100}"# + "\n"
            + #"{"step_index":2,"type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-03T11:01:00Z","model":"gemini-4-neon","input_tokens":2000,"output_tokens":200}"# + "\n"
        try Data(initialLines.utf8).write(to: truncURL)

        let collector = AntigravityUsageCollector(roots: [root], cacheFileURL: cacheURL)
        let first = try await collector.collect()
        #expect(first.turns.count == 2)

        // Truncate in-place (preserving inode, shrinking size < parsedByteOffset)
        let shorterLine =
            #"{"step_index":1,"type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-03T11:05:00Z","model":"claude-sonnet-4-6","input_tokens":999,"output_tokens":99}"# + "\n"
        do {
            let handle = try FileHandle(forWritingTo: truncURL)
            defer { try? handle.close() }
            try handle.truncate(atOffset: 0)
            try handle.write(contentsOf: Data(shorterLine.utf8))
        }

        let afterTrunc = try await collector.collect()
        #expect(afterTrunc.turns.count == 1)
        #expect(afterTrunc.turns[0].rawModelID == "claude-sonnet-4-6")
        #expect(afterTrunc.turns[0].inputTokens == 999)
        let truthAfterTrunc = try await AntigravityUsageCollector(roots: [root], cacheFileURL: nil).collect()
        #expect(afterTrunc.turns == truthAfterTrunc.turns)

        // Inode replacement via atomic rename() with larger content (size >= old offset, different inode!)
        let replacementTmp = dir.appendingPathComponent("replacement.jsonl", isDirectory: false)
        let replacementLines =
            #"{"step_index":10,"type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-03T12:00:00Z","model":"gemini-4-hydrogen","input_tokens":5555,"output_tokens":555,"cache_read_tokens":10000}"# + "\n"
            + #"{"step_index":11,"type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-03T12:01:00Z","model":"gemini-4-hydrogen","input_tokens":6666,"output_tokens":666,"cache_read_tokens":20000}"# + "\n"
        try Data(replacementLines.utf8).write(to: replacementTmp)
        #expect(rename(replacementTmp.path, truncURL.path) == 0)

        let afterRename = try await collector.collect()
        #expect(afterRename.turns.count == 2)
        #expect(Set(afterRename.turns.map(\.stepIndex)) == [10, 11])
        let truthAfterRename = try await AntigravityUsageCollector(roots: [root], cacheFileURL: nil).collect()
        #expect(afterRename.turns == truthAfterRename.turns)

        // --- Part B: Path A Redundancy Pruning & Full Recovery When Path A DB Is Deleted ---
        let hybridRoot = dir.appendingPathComponent("agy-hybrid", isDirectory: true)
        let hybridCacheURL = dir.appendingPathComponent("cache/hybrid-cache.sqlite", isDirectory: false)
        let hybridDBURL = hybridRoot.appendingPathComponent("conversations/conv-hybrid.db", isDirectory: false)
        let hybridLogsDir = hybridRoot.appendingPathComponent("brain/conv-hybrid/.system_generated/logs", isDirectory: true)
        try FileManager.default.createDirectory(at: hybridLogsDir, withIntermediateDirectories: true)
        let hybridTranscriptURL = hybridLogsDir.appendingPathComponent("transcript_full.jsonl", isDirectory: false)

        // Path A DB covers steps 1 and 2
        do {
            let db = try Self.openWritableDB(at: hybridDBURL)
            defer { _ = sqlite3_close(db) }
            try Self.createAntigravitySchema(db)
            try Self.insertStep(
                db,
                idx: 1,
                stepType: 15,
                status: 3,
                metadata: Self.makeStepMetadataBlob(epochSeconds: 1_796_320_000, generationIndex: 0, omitZeroTag3: true)
            )
            try Self.insertGenMetadata(
                db,
                idx: 0,
                data: Self.makeGenMetadataBlob(
                    canonicalModel: "gemini-4-neon",
                    ttftMs: 800,
                    streamingMs: 2_500,
                    inputTokens: 10_000,
                    outputTokens: 700
                )
            )
            try Self.insertStep(
                db,
                idx: 2,
                stepType: 15,
                status: 3,
                metadata: Self.makeStepMetadataBlob(epochSeconds: 1_796_320_060, generationIndex: 1)
            )
            try Self.insertGenMetadata(
                db,
                idx: 1,
                data: Self.makeGenMetadataBlob(
                    canonicalModel: "gemini-4-neon",
                    ttftMs: 900,
                    streamingMs: 2_800,
                    inputTokens: 12_000,
                    outputTokens: 800
                )
            )
        }

        // Path B transcript covers steps 1, 2 (overlapping) + step 3 (unique to transcript!)
        let hybridLines =
            #"{"step_index":1,"type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-03T13:00:00Z","model":"gemini-4-neon","input_tokens":10000,"output_tokens":700}"# + "\n"
            + #"{"step_index":2,"type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-03T13:01:00Z","model":"gemini-4-neon","input_tokens":12000,"output_tokens":800}"# + "\n"
            + #"{"step_index":3,"type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-03T13:02:00Z","model":"claude-sonnet-4-6","input_tokens":4500,"output_tokens":350}"# + "\n"
        try Data(hybridLines.utf8).write(to: hybridTranscriptURL)

        let hybridCollector = AntigravityUsageCollector(roots: [hybridRoot], cacheFileURL: hybridCacheURL)
        let hybridPass1 = try await hybridCollector.collect()
        #expect(hybridPass1.turns.count == 3)
        let hybridByStep1 = Dictionary(uniqueKeysWithValues: hybridPass1.turns.map { ($0.stepIndex, $0) })
        #expect(hybridByStep1[1]?.source == .sqliteProtobuf)
        #expect(hybridByStep1[2]?.source == .sqliteProtobuf)
        #expect(hybridByStep1[3]?.source == .transcriptJSONL)

        // Fresh collector hydrated from SQLite cache preserves deduplicated turns on cache hit
        let hybridWarmCollector = AntigravityUsageCollector(roots: [hybridRoot], cacheFileURL: hybridCacheURL)
        let hybridPass2 = try await hybridWarmCollector.collect()
        #expect(hybridPass2.cacheHits == 2)
        #expect(hybridPass2.turns == hybridPass1.turns)

        // Delete Path A DB -> next collect MUST detect missing Path A DB, rescan transcript from offset 0, and recover ALL 3 turns!
        try FileManager.default.removeItem(at: hybridDBURL)
        let hybridAfterDelete = try await hybridWarmCollector.collect()
        #expect(hybridAfterDelete.turns.count == 3)
        let recoveredByStep = Dictionary(uniqueKeysWithValues: hybridAfterDelete.turns.map { ($0.stepIndex, $0) })
        #expect(recoveredByStep[1]?.source == .transcriptJSONL)
        #expect(recoveredByStep[1]?.inputTokens == 10_000)
        #expect(recoveredByStep[2]?.source == .transcriptJSONL)
        #expect(recoveredByStep[2]?.inputTokens == 12_000)
        #expect(recoveredByStep[3]?.source == .transcriptJSONL)
        #expect(recoveredByStep[3]?.inputTokens == 4_500)

        let hybridGroundTruth = try await AntigravityUsageCollector(roots: [hybridRoot], cacheFileURL: nil).collect()
        #expect(hybridAfterDelete.turns == hybridGroundTruth.turns)
    }

    // MARK: - 4. Stability, Fault Isolation & Circuit Breakers

    @Test("SQLITE_BUSY transient ~30ms lock recovers via jittered retry and persistent lock isolates healthy DBs cleanly")
    func sqliteBusyTransientRetryAndPersistentSnapshotIsolation() async throws {
        let dir = try Self.makeTempDir("busy-retry-isolation")
        defer { try? FileManager.default.removeItem(at: dir) }

        let root = dir.appendingPathComponent("agy-root", isDirectory: true)
        let db1URL = root.appendingPathComponent("conversations/conv-healthy.db", isDirectory: false)
        let db2URL = root.appendingPathComponent("conversations/conv-busy.db", isDirectory: false)
        let cacheURL = dir.appendingPathComponent("cache/usage-cache.sqlite", isDirectory: false)

        // Create db1 (2 turns) and db2 (1 turn), both WAL mode
        do {
            let db1 = try Self.openWritableDB(at: db1URL)
            defer { _ = sqlite3_close(db1) }
            try Self.createAntigravitySchema(db1)
            try Self.execSQL(db1, "PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0;")
            for i in 0..<2 {
                try Self.insertStep(
                    db1,
                    idx: Int64(i + 1),
                    stepType: 15,
                    status: 3,
                    metadata: Self.makeStepMetadataBlob(
                        epochSeconds: 1_796_400_000 + Int64(i * 60),
                        generationIndex: i,
                        omitZeroTag3: i == 0
                    )
                )
                try Self.insertGenMetadata(
                    db1,
                    idx: Int64(i),
                    data: Self.makeGenMetadataBlob(
                        canonicalModel: "gemini-4-neon",
                        inputTokens: Int64(10_000 + i * 1_000),
                        outputTokens: 500
                    )
                )
            }
        }
        try Self.createSingleTurnDB(
            at: db2URL,
            epochSeconds: 1_796_400_500,
            stepIdx: 1,
            model: "claude-opus-5-5",
            inputTokens: 5_000,
            outputTokens: 400,
            walMode: true
        )

        let collector = AntigravityUsageCollector(roots: [root], cacheFileURL: cacheURL)
        let initial = try await collector.collect()
        #expect(initial.turns.count == 3)
        #expect(initial.skippedBusyDatabases == 0)

        // --- Part A: Transient ~30ms EXCLUSIVE lock on db2 recovers via jittered retry ---
        let lockAcquired = AsyncLatch()
        let unlockDone = AsyncLatch()
        let threadFailure = ThreadSafeBox<String?>(nil)
        let db2Path = db2URL.path
        let step2Blob = Self.makeStepMetadataBlob(epochSeconds: 1_796_400_600, generationIndex: 1)
        let gen1Blob = Self.makeGenMetadataBlob(
            canonicalModel: "claude-opus-5-5",
            inputTokens: 8_500,
            outputTokens: 650
        )

        DispatchQueue.global(qos: .userInitiated).async {
            defer {
                lockAcquired.signal()
                unlockDone.signal()
            }
            do {
                let db = try Self.openWritableDB(at: URL(fileURLWithPath: db2Path))
                defer { _ = sqlite3_close(db) }
                try Self.execSQL(db, "PRAGMA locking_mode=EXCLUSIVE; BEGIN EXCLUSIVE;")
                try Self.insertStep(db, idx: 2, stepType: 15, status: 3, metadata: step2Blob)
                try Self.insertGenMetadata(db, idx: 1, data: gen1Blob)
                try Self.execSQL(db, "COMMIT;")
                lockAcquired.signal()
                usleep(70_000) // 70ms > 50ms sqliteBusyTimeoutMs -> forces async jittered retry, well inside ~230ms budget
                try Self.execSQL(db, "PRAGMA locking_mode=NORMAL; SELECT 1 FROM steps LIMIT 1;")
            } catch {
                threadFailure.set(String(describing: error))
            }
        }

        await lockAcquired.wait()
        let transientResult = try await collector.collect()
        await unlockDone.wait()

        #expect(threadFailure.get() == nil, "Background lock helper failed: \(threadFailure.get() ?? "")")
        #expect(transientResult.skippedBusyDatabases == 0)
        #expect(transientResult.turns.count == 4)
        #expect(transientResult.turns.contains { $0.conversationID == "conv-busy" && $0.stepIndex == 2 && $0.inputTokens == 8_500 })

        // --- Part B: Persistent lock on db2 preserves db1 cache hits + db2 cached turns, then recovers once unlocked ---
        var persistentDB2: OpaquePointer? = try Self.openWritableDB(at: db2URL)
        defer {
            if let handle = persistentDB2 {
                _ = sqlite3_close(handle)
            }
        }
        let persistentHandle = try #require(persistentDB2)
        try Self.execSQL(persistentHandle, "PRAGMA locking_mode=EXCLUSIVE; BEGIN EXCLUSIVE;")
        try Self.insertStep(
            persistentHandle,
            idx: 3,
            stepType: 15,
            status: 3,
            metadata: Self.makeStepMetadataBlob(epochSeconds: 1_796_400_700, generationIndex: 2)
        )
        try Self.insertGenMetadata(
            persistentHandle,
            idx: 2,
            data: Self.makeGenMetadataBlob(canonicalModel: "claude-opus-5-5", inputTokens: 9_900, outputTokens: 700)
        )
        try Self.execSQL(persistentHandle, "COMMIT;") // Keeps EXCLUSIVE lock while locking_mode=EXCLUSIVE!

        let busyPass = try await collector.collect()
        #expect(busyPass.skippedBusyDatabases == 1)
        #expect(busyPass.cacheHits >= 1) // db1 MUST remain a cache hit without thrashing
        #expect(busyPass.contentRevision == transientResult.contentRevision) // lastDeduplicatedSnapshot preserved without avalanche
        #expect(busyPass.turns.count == 4) // db1 (2) + db2 cached prior turns (2)
        #expect(busyPass.turns.filter { $0.conversationID == "conv-healthy" }.count == 2)

        // Release db2 exclusive WAL lock by switching back to NORMAL and closing the writer handle -> next collect recovers step 3 cleanly.
        try Self.execSQL(persistentHandle, "PRAGMA locking_mode=NORMAL;")
        _ = sqlite3_close(persistentHandle)
        persistentDB2 = nil
        let recoveredPass = try await collector.collect()
        #expect(recoveredPass.skippedBusyDatabases == 0)
        #expect(recoveredPass.cacheHits >= 1)
        #expect(recoveredPass.turns.count == 5)
        #expect(recoveredPass.turns.contains { $0.conversationID == "conv-busy" && $0.stepIndex == 3 && $0.inputTokens == 9_900 })
    }

    @Test("Corrupt-file negative-cache circuit breaker isolates broken DBs, auto-recovers on replacement, and counts protobuf decode failures without dropping valid turns")
    func corruptDatabaseNegativeCacheCircuitBreakerAndProtobufFailureCounter() async throws {
        let dir = try Self.makeTempDir("corrupt-circuit-proto")
        defer { try? FileManager.default.removeItem(at: dir) }

        let root = dir.appendingPathComponent("agy-root", isDirectory: true)
        let convDir = root.appendingPathComponent("conversations", isDirectory: true)
        try FileManager.default.createDirectory(at: convDir, withIntermediateDirectories: true)
        let cacheURL = dir.appendingPathComponent("cache/usage-cache.sqlite", isDirectory: false)

        let healthyDBURL = convDir.appendingPathComponent("conv-healthy.db", isDirectory: false)
        let corruptDBURL = convDir.appendingPathComponent("conv-corrupt.db", isDirectory: false)

        // Healthy DB with 1 valid turn + 1 step with malformed steps.metadata protobuf + 1 step with malformed gen_metadata protobuf
        do {
            let db = try Self.openWritableDB(at: healthyDBURL)
            defer { _ = sqlite3_close(db) }
            try Self.createAntigravitySchema(db)
            // Valid step 1
            try Self.insertStep(
                db,
                idx: 1,
                stepType: 15,
                status: 3,
                metadata: Self.makeStepMetadataBlob(epochSeconds: 1_796_500_000, generationIndex: 0, omitZeroTag3: true)
            )
            try Self.insertGenMetadata(
                db,
                idx: 0,
                data: Self.makeGenMetadataBlob(canonicalModel: "gemini-4-neon", inputTokens: 14_000, outputTokens: 900)
            )
            // Malformed steps.metadata protobuf (truncated length-delimited field: claims 127 bytes, only 2 present)
            try Self.insertStep(
                db,
                idx: 2,
                stepType: 15,
                status: 3,
                metadata: Data([0x0A, 0x7F, 0x01, 0x02])
            )
            // Valid step 3 pointing to malformed gen_metadata.data protobuf
            try Self.insertStep(
                db,
                idx: 3,
                stepType: 15,
                status: 3,
                metadata: Self.makeStepMetadataBlob(epochSeconds: 1_796_500_060, generationIndex: 1)
            )
            try Self.insertGenMetadata(
                db,
                idx: 1,
                data: Data([0x0A, 0x7F, 0xFF, 0xFE])
            )
        }

        // Corrupted non-SQLite DB file
        try Data("NOT_A_VALID_SQLITE_DATABASE_HEADER_PAYLOAD".utf8).write(to: corruptDBURL)

        let collector = AntigravityUsageCollector(roots: [root], cacheFileURL: cacheURL)

        // Collect 1: healthy step 1 succeeds, malformed protobufs counted, corrupted DB reported
        let pass1 = try await collector.collect()
        #expect(pass1.turns.count == 1)
        #expect(pass1.turns[0].conversationID == "conv-healthy")
        #expect(pass1.turns[0].stepIndex == 1)
        #expect(pass1.turns[0].inputTokens == 14_000)
        #expect(pass1.corruptedDatabases == 1)
        #expect(pass1.protobufDecodeFailures == 2)

        // Collect 2: unchanged corrupted DB hits negative-cache circuit breaker cleanly while healthy DB hits cache
        let pass2 = try await collector.collect()
        #expect(pass2.turns == pass1.turns)
        #expect(pass2.cacheHits >= 1)
        #expect(pass2.scannedDatabases == 0)
        #expect(pass2.corruptedDatabases == 1)

        // Overwrite corrupted DB with a valid SQLite DB (new inode via atomic replace!)
        let repairedTmp = dir.appendingPathComponent("repaired-tmp.db", isDirectory: false)
        try Self.createSingleTurnDB(
            at: repairedTmp,
            epochSeconds: 1_796_500_120,
            stepIdx: 1,
            model: "claude-sonnet-4-6",
            inputTokens: 6_500,
            outputTokens: 550
        )
        #expect(rename(repairedTmp.path, corruptDBURL.path) == 0)

        // Collect 3: circuit breaker automatically invalidates on fingerprint change and recovers the repaired DB!
        let pass3 = try await collector.collect()
        #expect(pass3.corruptedDatabases == 0)
        #expect(pass3.turns.count == 2)
        let repairedTurn = try #require(pass3.turns.first { $0.conversationID == "conv-corrupt" })
        #expect(repairedTurn.rawModelID == "claude-sonnet-4-6")
        #expect(repairedTurn.inputTokens == 6_500)
        #expect(repairedTurn.outputTokens == 550)
    }
}

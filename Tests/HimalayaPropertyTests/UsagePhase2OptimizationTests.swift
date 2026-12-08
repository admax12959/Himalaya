import Darwin
import Foundation
import HimalayaCore
import HimalayaInfra
@testable import HimalayaFeatures
import os
import SQLite3
import Testing

@Suite("UsagePhase2Optimization: FSEvents Watcher, Two-Phase Hydration, Delta Index & UI Hot Path")
struct UsagePhase2OptimizationTests {

    // MARK: - Isolated Temp Dir, Concurrency & SQLite Fixture Helpers

    private static let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private final class EventRecorder: @unchecked Sendable {
        private let lock = OSAllocatedUnfairLock<[UsageDirectoryChangeEvent]>(initialState: [])

        func append(_ event: UsageDirectoryChangeEvent) {
            lock.withLock { $0.append(event) }
        }

        var count: Int {
            lock.withLock { $0.count }
        }

        var events: [UsageDirectoryChangeEvent] {
            lock.withLock { $0 }
        }
    }

    private static func makeTempDir(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-usage-phase2-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func waitUntil(
        timeoutMs: Int,
        pollIntervalMs: Int = 15,
        predicate: @escaping @Sendable () async -> Bool
    ) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(timeoutMs))
        while ContinuousClock.now < deadline {
            if await predicate() {
                return true
            }
            try? await Task.sleep(for: .milliseconds(pollIntervalMs))
        }
        return await predicate()
    }

    private static func utcCalendar() -> Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        return cal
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
        generationIndex: Int,
        omitZeroTag3: Bool = false
    ) -> Data {
        var bytes: [UInt8] = []
        let tsMsg = signedVarintField(1, epochSeconds) + signedVarintField(2, 0)
        bytes += lengthDelimitedField(1, tsMsg)
        var tag20Msg: [UInt8] = varintField(1, 1) + varintField(2, 42) + varintField(4, 1)
        if !(omitZeroTag3 && generationIndex == 0) {
            tag20Msg += varintField(3, UInt64(generationIndex))
        }
        bytes += lengthDelimitedField(20, tag20Msg)
        return Data(bytes)
    }

    private static func makeGenMetadataBlob(
        canonicalModel: String = "gemini-4-neon",
        displayLabel: String = "Gemini 4 Neon (High)",
        ttftMs: Int64 = 1_000,
        streamingMs: Int64 = 3_500,
        inputTokens: Int64 = 12_000,
        outputTokens: Int64 = 900,
        cacheReadTokens: Int64 = 50_000,
        responseId: String = "resp-0"
    ) -> Data {
        var usageMsg: [UInt8] = []
        usageMsg += signedVarintField(1, 532)
        usageMsg += signedVarintField(2, inputTokens)
        usageMsg += signedVarintField(3, outputTokens)
        usageMsg += signedVarintField(5, cacheReadTokens)
        usageMsg += signedVarintField(6, 24)
        usageMsg += signedVarintField(9, 300)
        usageMsg += signedVarintField(10, max(0, outputTokens - 300))
        usageMsg += stringField(11, responseId)

        var responseMsg: [UInt8] = []
        responseMsg += stringField(19, canonicalModel)
        responseMsg += stringField(21, displayLabel)
        let ttftDur = signedVarintField(1, ttftMs / 1_000) + signedVarintField(2, (ttftMs % 1_000) * 1_000_000)
        responseMsg += lengthDelimitedField(11, ttftDur)
        let streamDur = signedVarintField(1, streamingMs / 1_000) + signedVarintField(2, (streamingMs % 1_000) * 1_000_000)
        responseMsg += lengthDelimitedField(12, streamDur)
        responseMsg += lengthDelimitedField(4, usageMsg)

        return Data(lengthDelimitedField(1, responseMsg))
    }

    private static func createConversationDB(
        at url: URL,
        turnCount: Int,
        baseEpoch: Int64,
        model: String,
        inputTokensBase: Int64,
        mtime: Date? = nil
    ) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        var db: OpaquePointer?
        let rc = sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
        guard rc == SQLITE_OK, let handle = db else {
            if let db { _ = sqlite3_close(db) }
            throw NSError(domain: "UsagePhase2OptimizationTests", code: Int(rc))
        }
        defer { _ = sqlite3_close(handle) }

        let schema = """
            PRAGMA synchronous=OFF;
            BEGIN;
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
        guard sqlite3_exec(handle, schema, nil, nil, nil) == SQLITE_OK else {
            throw NSError(domain: "UsagePhase2OptimizationTests", code: 1)
        }

        for i in 0..<turnCount {
            var stepStmt: OpaquePointer?
            defer { _ = sqlite3_finalize(stepStmt) }
            guard sqlite3_prepare_v2(
                handle,
                "INSERT INTO steps (idx, step_type, status, metadata) VALUES (?1, 15, 3, ?2)",
                -1,
                &stepStmt,
                nil
            ) == SQLITE_OK, let stepStmt else {
                throw NSError(domain: "UsagePhase2OptimizationTests", code: 2)
            }
            let stepMeta = makeStepMetadataBlob(
                epochSeconds: baseEpoch + Int64(i * 60),
                generationIndex: i,
                omitZeroTag3: i == 0
            )
            sqlite3_bind_int64(stepStmt, 1, Int64(i + 1))
            let stepRC: Int32 = stepMeta.withUnsafeBytes { raw in
                sqlite3_bind_blob(stepStmt, 2, raw.baseAddress, Int32(stepMeta.count), sqliteTransient)
                return sqlite3_step(stepStmt)
            }
            guard stepRC == SQLITE_DONE else {
                throw NSError(domain: "UsagePhase2OptimizationTests", code: Int(stepRC))
            }

            var genStmt: OpaquePointer?
            defer { _ = sqlite3_finalize(genStmt) }
            guard sqlite3_prepare_v2(
                handle,
                "INSERT INTO gen_metadata (idx, data, size) VALUES (?1, ?2, ?3)",
                -1,
                &genStmt,
                nil
            ) == SQLITE_OK, let genStmt else {
                throw NSError(domain: "UsagePhase2OptimizationTests", code: 3)
            }
            let genBlob = makeGenMetadataBlob(
                canonicalModel: model,
                inputTokens: inputTokensBase + Int64(i * 500),
                outputTokens: 700 + Int64(i * 50),
                responseId: "resp-\(url.deletingPathExtension().lastPathComponent)-\(i)"
            )
            sqlite3_bind_int64(genStmt, 1, Int64(i))
            let genRC: Int32 = genBlob.withUnsafeBytes { raw in
                sqlite3_bind_blob(genStmt, 2, raw.baseAddress, Int32(genBlob.count), sqliteTransient)
                sqlite3_bind_int64(genStmt, 3, Int64(genBlob.count))
                return sqlite3_step(genStmt)
            }
            guard genRC == SQLITE_DONE else {
                throw NSError(domain: "UsagePhase2OptimizationTests", code: Int(genRC))
            }
        }

        guard sqlite3_exec(handle, "COMMIT;", nil, nil, nil) == SQLITE_OK else {
            throw NSError(domain: "UsagePhase2OptimizationTests", code: 4)
        }
        if let mtime {
            try FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: url.path)
        }
    }

    // MARK: - 1. macOS FSEvents Directory Watcher (`UsageDirectoryWatcher`)

    @Test("UsageDirectoryWatcher delivers coalesced events for .db-wal/transcripts, ignores unrelated files, and enforces idempotent start/stop lifecycle")
    func fsEventsWatcherDeliveryCoalescingFilteringAndLifecycle() async throws {
        let dir = try Self.makeTempDir("fsevents-watcher")
        defer { try? FileManager.default.removeItem(at: dir) }

        let root = dir.appendingPathComponent("agy-root", isDirectory: true)
        let convDir = root.appendingPathComponent("conversations", isDirectory: true)
        let logsDir = root.appendingPathComponent("brain/conv-1/.system_generated/logs", isDirectory: true)
        try FileManager.default.createDirectory(at: convDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true)

        // Nonexistent root and symlinked root return false gracefully without crashing.
        let missingRoot = dir.appendingPathComponent("does-not-exist", isDirectory: true)
        let missingWatcher = UsageDirectoryWatcher(roots: [missingRoot], debounceInterval: 0.05)
        #expect(missingWatcher.start { _ in } == false)
        #expect(missingWatcher.isRunning == false)
        missingWatcher.stop()

        let symlinkRoot = dir.appendingPathComponent("symlink-root", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: symlinkRoot, withDestinationURL: root)
        let symlinkWatcher = UsageDirectoryWatcher(roots: [symlinkRoot], debounceInterval: 0.05)
        #expect(symlinkWatcher.start { _ in } == false)
        #expect(symlinkWatcher.isRunning == false)
        symlinkWatcher.stop()

        let recorder = EventRecorder()
        let watcher = UsageDirectoryWatcher(roots: [root], debounceInterval: 0.05)
        defer { watcher.stop() }

        #expect(watcher.isRunning == false)
        let started = watcher.start { event in
            recorder.append(event)
        }
        #expect(started == true)
        #expect(watcher.isRunning == true)

        // Idempotent second start() while already running.
        #expect(watcher.start { _ in } == true)
        #expect(watcher.isRunning == true)

        // Let FSEvents settle past directory creation latency.
        try await Task.sleep(for: .milliseconds(120))
        let baselineAfterSetup = recorder.count

        // 1. Real .db-wal write delivers an event.
        let walURL = convDir.appendingPathComponent("conv-live.db-wal", isDirectory: false)
        try Data("wal-frame-1".utf8).write(to: walURL)
        let sawWAL = await Self.waitUntil(timeoutMs: 2_500) {
            recorder.count > baselineAfterSetup
        }
        #expect(sawWAL, "Expected FSEvents watcher to fire on .db-wal write")

        // 2. Real transcript_full.jsonl write delivers an event.
        try await Task.sleep(for: .milliseconds(120))
        let countBeforeTranscript = recorder.count
        let transcriptURL = logsDir.appendingPathComponent("transcript_full.jsonl", isDirectory: false)
        try Data("{\"step_index\":1}\n".utf8).write(to: transcriptURL)
        let sawTranscript = await Self.waitUntil(timeoutMs: 2_500) {
            recorder.count > countBeforeTranscript
        }
        #expect(sawTranscript, "Expected FSEvents watcher to fire on transcript_full.jsonl write")

        // 3. Burst coalescing: 20 rapid synchronous writes coalesce into far fewer than 20 callbacks.
        // Avoid yielding with `Task.sleep` inside the burst loop so 3-vCPU CI scheduling jitter
        // cannot stretch 20 writes across multiple 50ms FSEvents debounce windows.
        try await Task.sleep(for: .milliseconds(140))
        let countBeforeBurst = recorder.count
        for i in 0..<20 {
            try Data("burst-frame-\(i)".utf8).write(to: walURL)
        }
        let sawBurst = await Self.waitUntil(timeoutMs: 2_500) {
            recorder.count > countBeforeBurst
        }
        #expect(sawBurst, "Expected coalesced callback after 20-write burst")
        try await Task.sleep(for: .milliseconds(180))
        let burstEvents = recorder.count - countBeforeBurst
        #expect(burstEvents >= 1)
        #expect(burstEvents <= 5, "Expected 20 rapid writes to coalesce cleanly, got \(burstEvents) events")

        // 4. Unrelated file filtering: notes.txt, preview.png, scratch.tmp MUST NOT emit spurious events.
        try await Task.sleep(for: .milliseconds(140))
        let countBeforeNoise = recorder.count
        try Data("plain text notes".utf8).write(to: root.appendingPathComponent("notes.txt"))
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: root.appendingPathComponent("preview.png"))
        try Data("temp".utf8).write(to: root.appendingPathComponent("scratch.tmp"))
        try await Task.sleep(for: .milliseconds(250))
        #expect(
            recorder.count == countBeforeNoise,
            "Expected unrelated files to be filtered out, got \(recorder.count - countBeforeNoise) spurious events"
        )

        // 5. Idempotent stop() silences subsequent writes completely.
        watcher.stop()
        #expect(watcher.isRunning == false)
        watcher.stop()
        #expect(watcher.isRunning == false)

        let countAfterStop = recorder.count
        try Data("post-stop-wal".utf8).write(to: convDir.appendingPathComponent("post-stop.db-wal"))
        try Data("post-stop-db".utf8).write(to: convDir.appendingPathComponent("post-stop.db"))
        try await Task.sleep(for: .milliseconds(250))
        #expect(recorder.count == countAfterStop, "Expected zero events after watcher.stop()")
    }

    // MARK: - 2. Two-Phase Cold-Start Hydration (`AntigravityUsageCollector.collect(now:scope:)`)

    @Test("Two-phase cold-start hydration scans recent DBs first, reuses them on follow-up full pass, and bypasses partial mode on warm cache")
    func twoPhaseColdStartHydrationAndWarmStartBypass() async throws {
        let dir = try Self.makeTempDir("two-phase-hydration")
        defer { try? FileManager.default.removeItem(at: dir) }

        let root = dir.appendingPathComponent("agy-root", isDirectory: true)
        let convDir = root.appendingPathComponent("conversations", isDirectory: true)
        let cacheURL = dir.appendingPathComponent("cache/usage-cache.sqlite", isDirectory: false)
        let now = Date(timeIntervalSince1970: 1_796_600_000)
        let recentMtime = now.addingTimeInterval(-3_600) // 1 hour ago
        let oldMtime = now.addingTimeInterval(-30 * 86_400) // 30 days ago

        // 3 recent DBs (2 turns each = 6 turns)
        for i in 0..<3 {
            let url = convDir.appendingPathComponent("conv-recent-\(i).db", isDirectory: false)
            try Self.createConversationDB(
                at: url,
                turnCount: 2,
                baseEpoch: Int64(recentMtime.timeIntervalSince1970) + Int64(i * 300),
                model: "gemini-4-neon",
                inputTokensBase: 10_000 + Int64(i * 1_000),
                mtime: recentMtime
            )
        }

        // 10 old DBs (2 turns each = 20 turns)
        for i in 0..<10 {
            let url = convDir.appendingPathComponent("conv-old-\(i).db", isDirectory: false)
            try Self.createConversationDB(
                at: url,
                turnCount: 2,
                baseEpoch: Int64(oldMtime.timeIntervalSince1970) + Int64(i * 300),
                model: "claude-sonnet-4-6",
                inputTokensBase: 5_000 + Int64(i * 500),
                mtime: oldMtime
            )
        }

        let collector = AntigravityUsageCollector(roots: [root], cacheFileURL: cacheURL)

        // Pass 1: Cold .recentPriority(7d) MUST scan ONLY the 3 recent DBs and mark isPartialHydration == true.
        let partial = try await collector.collect(now: now, scope: .recentPriority(windowSeconds: 7 * 86_400))
        #expect(partial.isPartialHydration == true)
        #expect(partial.scannedDatabases == 3)
        #expect(partial.turns.count == 6)
        #expect(Set(partial.turns.map(\.conversationID)) == ["conv-recent-0", "conv-recent-1", "conv-recent-2"])

        // Pass 2: Follow-up .full MUST reuse the 3 cached recent DBs and scan ONLY the 10 deferred old DBs!
        let full = try await collector.collect(now: now, scope: .full)
        #expect(full.isPartialHydration == false)
        #expect(full.cacheHits >= 3)
        #expect(full.scannedDatabases == 10)
        #expect(full.turns.count == 26)

        let groundTruth = try await AntigravityUsageCollector(roots: [root], cacheFileURL: nil).collect(now: now)
        #expect(full.turns == groundTruth.turns)

        // Pass 3: Warm .recentPriority on a fresh collector hydrated from disk cache MUST bypass partial mode and return complete turns!
        let warmCollector = AntigravityUsageCollector(roots: [root], cacheFileURL: cacheURL)
        let warm = try await warmCollector.collect(now: now, scope: .recentPriority(windowSeconds: 7 * 86_400))
        #expect(warm.isPartialHydration == false)
        #expect(warm.cacheHits == 13)
        #expect(warm.scannedDatabases == 0)
        #expect(warm.turns == groundTruth.turns)

        // Edge case: Cold .recentPriority when ALL files are recent -> isPartialHydration == false.
        let recentOnlyRoot = dir.appendingPathComponent("recent-only-root", isDirectory: true)
        let recentOnlyDB = recentOnlyRoot.appendingPathComponent("conversations/conv-only.db", isDirectory: false)
        try Self.createConversationDB(
            at: recentOnlyDB,
            turnCount: 1,
            baseEpoch: Int64(recentMtime.timeIntervalSince1970),
            model: "gemini-4-neon",
            inputTokensBase: 8_000,
            mtime: recentMtime
        )
        let recentOnlyCollector = AntigravityUsageCollector(roots: [recentOnlyRoot], cacheFileURL: nil)
        let recentOnlyResult = try await recentOnlyCollector.collect(
            now: now,
            scope: .recentPriority(windowSeconds: 7 * 86_400)
        )
        #expect(recentOnlyResult.isPartialHydration == false)
        #expect(recentOnlyResult.turns.count == 1)
    }

    // MARK: - 3. Incremental `UsageAggregator.updatePreparedIndex` Equivalence, Fallbacks & Zero-Copy Slicing

    @Test("UsageAggregator.updatePreparedIndex matches full prepareIndex bit-for-bit across 1,500+ turns, H-PATE v2 edge cases, fallbacks, and zero-copy prefix slices")
    func incrementalUpdatePreparedIndexMatchesFullRebuildBitForBit() throws {
        let now = Date(timeIntervalSince1970: 1_796_700_000)
        let calendar = Self.utcCalendar()
        let catalog = BundledPricingSnapshot.defaultCatalog

        let models: [(raw: String, label: String)] = [
            ("gemini-4-neon-high", "Gemini 4 Neon (High)"),
            ("claude-opus-5-5-medium", "Claude Opus 5.5 (Medium)"),
            ("claude-sonnet-4-6-thinking", "Claude Sonnet 4.6 (Thinking)"),
            ("gemini-4-hydrogen-low", "Gemini 4 Hydrogen (Low)")
        ]

        // Build 1,500 realistic historical turns spanning 24h, 7d, 30d, and >30d with native streaming,
        // buffered turns, and shared generations.
        var baseTurns: [RawUsageTurn] = []
        baseTurns.reserveCapacity(1_500)
        var metadata: [String: UsageConversationMetadata] = [:]

        for i in 0..<1_500 {
            let convIdx = i / 25
            let convID = String(format: "conv-delta-%03d", convIdx)
            if metadata[convID] == nil {
                metadata[convID] = UsageConversationMetadata(
                    conversationID: convID,
                    title: "Session \(convIdx)",
                    workspaceURI: "file:///workspace/project-\(convIdx % 5)",
                    parentConversationID: nil,
                    nestingDepth: 0,
                    agentName: nil,
                    clientSurface: convIdx.isMultiple(of: 2) ? .antigravity : .antigravityCLI
                )
            }
            let modelSpec = models[i % models.count]
            // Spread timestamps across 0..45 days so 24H, 7D, 30D, and All all have distinct counts.
            let ageSeconds: TimeInterval
            switch i % 4 {
            case 0: ageSeconds = Double((i % 200) * 300 + 60) // within 24h
            case 1: ageSeconds = Double(2 * 86_400 + (i % 100) * 1_800) // within 7d
            case 2: ageSeconds = Double(12 * 86_400 + (i % 100) * 3_600) // within 30d
            default: ageSeconds = Double(35 * 86_400 + (i % 100) * 3_600) // > 30d
            }
            let isBuffered = (i % 19 == 0)
            let isSharedGen = (i % 31 == 0)
            let sharedGenIdx = isSharedGen ? 0 : (i % 25)
            let sharedRespID = isSharedGen ? "shared-resp-\(convIdx)" : "resp-\(convIdx)-\(i)"

            baseTurns.append(
                RawUsageTurn(
                    conversationID: convID,
                    stepIndex: (i % 25) + 1,
                    timestamp: now.addingTimeInterval(-ageSeconds),
                    rawModelID: modelSpec.raw,
                    displayLabel: modelSpec.label,
                    inputTokens: Int64(8_000 + (i % 40) * 500),
                    outputTokens: Int64(600 + (i % 25) * 80),
                    thinkingTokens: Int64(200 + (i % 15) * 40),
                    cacheReadTokens: Int64(40_000 + (i % 30) * 2_000),
                    cacheWriteTokens: (i % 5 == 0) ? 2_500 : 0,
                    ttftMs: isBuffered ? 1_400 : Int64(700 + (i % 10) * 100),
                    streamingMs: isBuffered ? 0 : Int64(4_000 + (i % 12) * 500),
                    hasNativeTiming: true,
                    hasExplicitCacheFields: true,
                    source: .sqliteProtobuf,
                    responseID: sharedRespID,
                    generationIndex: sharedGenIdx,
                    clientSurface: convIdx.isMultiple(of: 2) ? .antigravity : .antigravityCLI
                )
            )
        }

        let initialIndex = UsageAggregator.prepareIndex(
            turns: baseTurns,
            catalog: catalog,
            calendar: calendar,
            conversationMetadata: metadata
        )
        #expect(initialIndex.records.count == 1_500)

        // Append 15 new turns covering normal streaming, buffered, shared-generation with existing conv-delta-000,
        // out-of-order older timestamp (10 days ago), and high-speed outlier!
        var deltaTurns: [RawUsageTurn] = []
        // 1. Shared generation with existing conv-delta-000 (generationIndex: 0, responseID: "shared-resp-0")
        deltaTurns.append(
            RawUsageTurn(
                conversationID: "conv-delta-000",
                stepIndex: 100,
                timestamp: now.addingTimeInterval(-120),
                rawModelID: "gemini-4-neon-high",
                displayLabel: "Gemini 4 Neon (High)",
                inputTokens: 15_000,
                outputTokens: 1_200,
                thinkingTokens: 400,
                cacheReadTokens: 80_000,
                ttftMs: 900,
                streamingMs: 5_000,
                hasNativeTiming: true,
                hasExplicitCacheFields: true,
                source: .sqliteProtobuf,
                responseID: "shared-resp-0",
                generationIndex: 0,
                clientSurface: .antigravity
            )
        )
        // 2. Buffered turn (streamingMs == 0)
        deltaTurns.append(
            RawUsageTurn(
                conversationID: "conv-delta-001",
                stepIndex: 101,
                timestamp: now.addingTimeInterval(-90),
                rawModelID: "claude-opus-5-5-medium",
                displayLabel: "Claude Opus 5.5 (Medium)",
                inputTokens: 18_000,
                outputTokens: 1_800,
                thinkingTokens: 600,
                cacheReadTokens: 60_000,
                ttftMs: 2_200,
                streamingMs: 0,
                hasNativeTiming: true,
                hasExplicitCacheFields: true,
                source: .sqliteProtobuf,
                responseID: "resp-delta-buffered",
                generationIndex: 101,
                clientSurface: .antigravityCLI
            )
        )
        // 3. Out-of-order older timestamp (10 days ago, inserting into the middle of sorted records)
        deltaTurns.append(
            RawUsageTurn(
                conversationID: "conv-delta-002",
                stepIndex: 102,
                timestamp: now.addingTimeInterval(-10 * 86_400),
                rawModelID: "claude-sonnet-4-6-thinking",
                displayLabel: "Claude Sonnet 4.6 (Thinking)",
                inputTokens: 9_500,
                outputTokens: 1_100,
                thinkingTokens: 350,
                cacheReadTokens: 45_000,
                ttftMs: 850,
                streamingMs: 6_200,
                hasNativeTiming: true,
                hasExplicitCacheFields: true,
                source: .sqliteProtobuf,
                responseID: "resp-delta-backfilled",
                generationIndex: 102,
                clientSurface: .antigravity
            )
        )
        // 4. Extreme high-speed outlier (tests H-PATE v2 envelope handling)
        deltaTurns.append(
            RawUsageTurn(
                conversationID: "conv-delta-003",
                stepIndex: 103,
                timestamp: now.addingTimeInterval(-60),
                rawModelID: "gemini-4-hydrogen-low",
                displayLabel: "Gemini 4 Hydrogen (Low)",
                inputTokens: 11_000,
                outputTokens: 4_500,
                thinkingTokens: 500,
                cacheReadTokens: 55_000,
                ttftMs: 400,
                streamingMs: 120,
                hasNativeTiming: true,
                hasExplicitCacheFields: true,
                source: .sqliteProtobuf,
                responseID: "resp-delta-outlier",
                generationIndex: 103,
                clientSurface: .antigravityCLI
            )
        )
        // 5..15: 11 normal streaming turns across all 4 models
        for k in 0..<11 {
            let modelSpec = models[k % models.count]
            deltaTurns.append(
                RawUsageTurn(
                    conversationID: "conv-delta-live",
                    stepIndex: k + 1,
                    timestamp: now.addingTimeInterval(-Double(50 - k * 3)),
                    rawModelID: modelSpec.raw,
                    displayLabel: modelSpec.label,
                    inputTokens: Int64(14_000 + k * 750),
                    outputTokens: Int64(950 + k * 90),
                    thinkingTokens: Int64(300 + k * 25),
                    cacheReadTokens: Int64(70_000 + k * 1_500),
                    cacheWriteTokens: k.isMultiple(of: 2) ? 3_000 : 0,
                    ttftMs: Int64(750 + k * 40),
                    streamingMs: Int64(4_800 + k * 350),
                    hasNativeTiming: true,
                    hasExplicitCacheFields: true,
                    source: .sqliteProtobuf,
                    responseID: "resp-delta-live-\(k)",
                    generationIndex: k,
                    clientSurface: .antigravity
                )
            )
        }
        #expect(deltaTurns.count == 15)

        let updatedTurns = baseTurns + deltaTurns
        let (incrementalIndex, usedIncremental) = UsageAggregator.updatePreparedIndex(
            previous: initialIndex,
            turns: updatedTurns,
            pricingCatalog: catalog,
            calendar: calendar,
            conversationMetadata: metadata
        )
        let fullIndex = UsageAggregator.prepareIndex(
            turns: updatedTurns,
            catalog: catalog,
            calendar: calendar,
            conversationMetadata: metadata
        )

        #expect(usedIncremental == true, "Expected O(delta) incremental path for 15 new turns on 1,500-turn index")
        #expect(incrementalIndex.records == fullIndex.records)
        #expect(incrementalIndex.aggregateAllRanges(now: now) == fullIndex.aggregateAllRanges(now: now))

        // Metadata-only update (0 new turns) MUST stay incremental and match full prepareIndex exactly.
        var updatedMetadata = metadata
        updatedMetadata["conv-delta-live"] = UsageConversationMetadata(
            conversationID: "conv-delta-live",
            title: "Live Delta Session",
            workspaceURI: "file:///workspace/himalaya",
            parentConversationID: nil,
            nestingDepth: 0,
            agentName: nil,
            clientSurface: .antigravity
        )
        let (metaIndex, metaUsedIncremental) = UsageAggregator.updatePreparedIndex(
            previous: incrementalIndex,
            turns: updatedTurns,
            pricingCatalog: catalog,
            calendar: calendar,
            conversationMetadata: updatedMetadata
        )
        let metaFull = UsageAggregator.prepareIndex(
            turns: updatedTurns,
            catalog: catalog,
            calendar: calendar,
            conversationMetadata: updatedMetadata
        )
        #expect(metaUsedIncremental == true)
        #expect(metaIndex.records == metaFull.records)
        #expect(metaIndex.aggregateAllRanges(now: now) == metaFull.aggregateAllRanges(now: now))

        // Fallback safety 1: Deleting a turn produces exact equality with fresh prepareIndex.
        let truncatedTurns = Array(updatedTurns.dropLast())
        let (afterDelete, _) = UsageAggregator.updatePreparedIndex(
            previous: metaIndex,
            turns: truncatedTurns,
            pricingCatalog: catalog,
            calendar: calendar,
            conversationMetadata: updatedMetadata
        )
        let fullAfterDelete = UsageAggregator.prepareIndex(
            turns: truncatedTurns,
            catalog: catalog,
            calendar: calendar,
            conversationMetadata: updatedMetadata
        )
        #expect(afterDelete.records == fullAfterDelete.records)
        #expect(afterDelete.aggregateAllRanges(now: now) == fullAfterDelete.aggregateAllRanges(now: now))

        // Fallback safety 2: Modifying PricingCatalog MUST invalidate cached pricing and match fresh prepareIndex!
        var repricedEntries = catalog.entriesByProvider
        if var googleBucket = repricedEntries["google"],
           let neonEntry = googleBucket["gemini-4-neon"] {
            let doubledBase = ModelPricingTierRates(
                inputPerMillion: neonEntry.baseRates.inputPerMillion * 2,
                outputPerMillion: neonEntry.baseRates.outputPerMillion * 2,
                cacheReadPerMillion: neonEntry.baseRates.cacheReadPerMillion.map { $0 * 2 },
                cacheWrite5mPerMillion: neonEntry.baseRates.cacheWrite5mPerMillion.map { $0 * 2 },
                cacheWrite1hPerMillion: neonEntry.baseRates.cacheWrite1hPerMillion.map { $0 * 2 }
            )
            googleBucket["gemini-4-neon"] = ModelPricingEntry(
                providerID: neonEntry.providerID,
                modelID: neonEntry.modelID,
                displayName: neonEntry.displayName,
                baseRates: doubledBase,
                contextThresholdTokens: neonEntry.contextThresholdTokens,
                aboveThreshold: neonEntry.aboveThreshold,
                contextWindowTokens: neonEntry.contextWindowTokens,
                effectiveDateSchedules: neonEntry.effectiveDateSchedules,
                sourceTier: neonEntry.sourceTier
            )
            repricedEntries["google"] = googleBucket
        }
        let repricedCatalog = PricingCatalog(
            schemaVersion: catalog.schemaVersion,
            generatedAt: catalog.generatedAt.addingTimeInterval(60),
            primarySource: catalog.primarySource,
            entriesByProvider: repricedEntries
        )
        let (repricedIndex, repricedUsedIncremental) = UsageAggregator.updatePreparedIndex(
            previous: metaIndex,
            turns: updatedTurns,
            pricingCatalog: repricedCatalog,
            calendar: calendar,
            conversationMetadata: updatedMetadata
        )
        let repricedFull = UsageAggregator.prepareIndex(
            turns: updatedTurns,
            catalog: repricedCatalog,
            calendar: calendar,
            conversationMetadata: updatedMetadata
        )
        #expect(repricedUsedIncremental == false, "PricingCatalog change MUST force full re-pricing")
        #expect(repricedIndex.records == repricedFull.records)
        #expect(repricedIndex.aggregateAllRanges(now: now) == repricedFull.aggregateAllRanges(now: now))
        #expect(repricedIndex.records != metaIndex.records, "Expected repriced catalog to actually change computed costs")

        // Fallback safety 3: Changing Calendar timezone MUST invalidate cached buckets and match fresh prepareIndex!
        var tokyoCal = Calendar(identifier: .gregorian)
        tokyoCal.timeZone = TimeZone(secondsFromGMT: 9 * 3_600) ?? .gmt
        let (tzIndex, tzUsedIncremental) = UsageAggregator.updatePreparedIndex(
            previous: metaIndex,
            turns: updatedTurns,
            pricingCatalog: catalog,
            calendar: tokyoCal,
            conversationMetadata: updatedMetadata
        )
        let tzFull = UsageAggregator.prepareIndex(
            turns: updatedTurns,
            catalog: catalog,
            calendar: tokyoCal,
            conversationMetadata: updatedMetadata
        )
        #expect(tzUsedIncremental == false, "Calendar change MUST force full bucket recomputation")
        #expect(tzIndex.records == tzFull.records)
        #expect(tzIndex.aggregateAllRanges(now: now) == tzFull.aggregateAllRanges(now: now))

        // Zero-copy prefix slicing: requestsSlice(for:now:) MUST match windowCount and aggregate(timeRange:now:).requests!
        for range in UsageTimeRange.allCases {
            let slice = metaIndex.requestsSlice(for: range, now: now)
            let expectedCount = metaIndex.windowCount(for: range, now: now)
            let agg = metaIndex.aggregate(timeRange: range, now: now)
            #expect(slice.count == expectedCount)
            #expect(Array(slice) == agg.requests)
        }
    }

    // MARK: - 4. UI Hot Path (`UsageRequestColumnMask` & `UsageViewModel` Progressive Hydration + Watcher Lifecycle)

    @Test("UsageRequestColumnMask fits cleanly in UInt16 with distinct bits and exact Set membership round-trip")
    func usageRequestColumnMaskRoundTripAndBitCapacity() {
        let allColumns = UsageRequestColumnID.allCases
        #expect(allColumns.count <= UInt16.bitWidth)

        // Every column maps to a unique bit index in 0..<16.
        let indices = allColumns.map { UsageRequestColumnMask.bitIndex(for: $0) }
        #expect(Set(indices).count == allColumns.count)
        for index in indices {
            #expect(index >= 0 && index < UInt16.bitWidth)
        }

        // .all contains every case; empty mask contains none.
        let emptyMask = UsageRequestColumnMask()
        for col in allColumns {
            #expect(UsageRequestColumnMask.all.contains(col))
            #expect(!emptyMask.contains(col))
        }

        // Singletons, arbitrary subsets, insert(_:), and remove(_:) match Set<UsageRequestColumnID> exactly.
        for col in allColumns {
            let single = UsageRequestColumnMask.bit(for: col)
            for probe in allColumns {
                #expect(single.contains(probe) == (probe == col))
            }
        }

        let subset: [UsageRequestColumnID] = [.time, .model, .cost, .speed, .duration]
        let subsetSet = Set(subset)
        var mask = UsageRequestColumnMask(columns: subset)
        for col in allColumns {
            #expect(mask.contains(col) == subsetSet.contains(col))
        }

        mask.insert(.cacheRead)
        #expect(mask.contains(.cacheRead))
        mask.remove(.speed)
        #expect(!mask.contains(.speed))
        #expect(mask.contains(.cost))
    }

    @MainActor
    @Test("UsageViewModel performs two-phase cold-start hydration, reacts to FSEvents live writes, and tears down watcher on visibility/activity/interval transitions")
    func usageViewModelProgressiveColdStartAndWatcherLifecycle() async throws {
        let dir = try Self.makeTempDir("vm-phase2-e2e")
        defer { try? FileManager.default.removeItem(at: dir) }

        let root = dir.appendingPathComponent("agy-root", isDirectory: true)
        let convDir = root.appendingPathComponent("conversations", isDirectory: true)
        let cacheURL = dir.appendingPathComponent("cache/usage-cache.sqlite", isDirectory: false)
        let now = Date(timeIntervalSince1970: 1_796_800_000)
        let recentMtime = now.addingTimeInterval(-1_800) // 30 minutes ago
        let oldMtime = now.addingTimeInterval(-30 * 86_400) // 30 days ago

        // 2 recent DBs (4 turns) + 4 old DBs (8 turns) = 12 turns total
        for i in 0..<2 {
            try Self.createConversationDB(
                at: convDir.appendingPathComponent("conv-vm-recent-\(i).db", isDirectory: false),
                turnCount: 2,
                baseEpoch: Int64(recentMtime.timeIntervalSince1970) + Int64(i * 180),
                model: "gemini-4-neon",
                inputTokensBase: 12_000 + Int64(i * 1_000),
                mtime: recentMtime
            )
        }
        for i in 0..<4 {
            try Self.createConversationDB(
                at: convDir.appendingPathComponent("conv-vm-old-\(i).db", isDirectory: false),
                turnCount: 2,
                baseEpoch: Int64(oldMtime.timeIntervalSince1970) + Int64(i * 180),
                model: "claude-sonnet-4-6",
                inputTokensBase: 7_000 + Int64(i * 500),
                mtime: oldMtime
            )
        }

        let prefs = AppPreferencesController(enableDiskPersistence: false)
        let collector = AntigravityUsageCollector(roots: [root], cacheFileURL: cacheURL)
        let vm = UsageViewModel(
            preferencesController: prefs,
            enableIO: true,
            collector: collector,
            pricingService: ModelPricingService(cacheDirectory: nil),
            overrideReferenceDate: now
        )
        defer {
            vm.setVisible(false)
        }

        vm.selectRangePreset(.all)
        #expect(vm.isDirectoryWatcherActiveForTesting == false)

        // Becoming visible + activating starts FSEvents watcher and runs cold-start progressive hydration (.recentPriority -> .full).
        vm.setVisible(true)
        vm.activateIfNeeded()
        #expect(vm.isDirectoryWatcherActiveForTesting == true)

        let hydratedFull = await Self.waitUntil(timeoutMs: 5_000) { @MainActor in
            vm.snapshot.totalRequests == 12 && !vm.isScanning
        }
        #expect(hydratedFull, "Expected UsageViewModel to complete progressive cold-start hydration to 12 turns without hanging")
        #expect(vm.snapshot.totalRequests == 12)
        #expect(!vm.isScanning)

        // Live FSEvents write while visible: dropping a new recent DB triggers automatic delta refresh to 13 turns!
        try Self.createConversationDB(
            at: convDir.appendingPathComponent("conv-vm-live.db", isDirectory: false),
            turnCount: 1,
            baseEpoch: Int64(now.timeIntervalSince1970) - 60,
            model: "gemini-4-hydrogen",
            inputTokensBase: 9_500,
            mtime: now
        )
        let pickedUpLive = await Self.waitUntil(timeoutMs: 5_000) { @MainActor in
            vm.snapshot.totalRequests == 13 && !vm.isScanning
        }
        #expect(pickedUpLive, "Expected FSEvents watcher to automatically refresh UsageViewModel to 13 turns")

        // Watcher lifecycle hygiene across window activity, refresh interval, and visibility transitions.
        vm.setWindowActive(false)
        #expect(vm.isDirectoryWatcherActiveForTesting == false)

        vm.setWindowActive(true)
        #expect(vm.isDirectoryWatcherActiveForTesting == true)

        vm.selectRefreshInterval(.off)
        #expect(vm.isDirectoryWatcherActiveForTesting == false)

        vm.selectRefreshInterval(.seconds60)
        #expect(vm.isDirectoryWatcherActiveForTesting == true)

        vm.setVisible(false)
        #expect(vm.isDirectoryWatcherActiveForTesting == false)
    }
}

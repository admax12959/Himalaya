public import Foundation
public import HimalayaCore
internal import Darwin
internal import os
internal import SQLite3

/// Controls whether a collection pass scans all discovered files or prioritizes
/// recent files first on a genuine cold start for sub-50ms progressive first paint.
public enum UsageCollectionScope: Sendable, Equatable {
    case full
    case recentPriority(windowSeconds: TimeInterval)
}

/// Summary of a single local Antigravity usage telemetry collection pass.
public struct UsageCollectionResult: Sendable, Equatable {
    public let turns: [RawUsageTurn]
    public let scannedDatabases: Int
    public let scannedTranscripts: Int
    public let skippedBusyDatabases: Int
    /// Number of `<root>/conversation_summaries.db` SQLite databases skipped due to active WAL lock contention.
    public let skippedBusySummaryDBs: Int
    public let cacheHits: Int
    public let collectedAt: Date
    /// Monotonic revision emitted by `AntigravityUsageCollector`; identical across 100% cache-hit scans
    /// so downstream consumers can skip O(N) array equality checks on `@MainActor`.
    public let contentRevision: UInt64?
    /// Read-only conversation metadata loaded and deduplicated from `<root>/conversation_summaries.db`.
    public let conversationMetadata: [String: UsageConversationMetadata]
    /// Number of SQLite databases (conversation or summary) encountered as corrupted/unreadable in this pass.
    public let corruptedDatabases: Int
    /// Number of protobuf blob decode failures encountered across `steps.metadata` and `gen_metadata.data`.
    public let protobufDecodeFailures: Int
    /// Number of Path A SQLite conversation databases satisfied via the incremental high-water cursor.
    public let incrementalDatabaseReads: Int
    /// Number of Path B JSONL transcripts satisfied via the incremental byte-offset cursor (`offset > 0`).
    public let incrementalTranscriptReads: Int
    /// `true` when `.recentPriority` deferred one or more cold historical files to a follow-up `.full` pass.
    public let isPartialHydration: Bool

    public init(
        turns: [RawUsageTurn],
        scannedDatabases: Int,
        scannedTranscripts: Int,
        skippedBusyDatabases: Int,
        cacheHits: Int,
        collectedAt: Date,
        contentRevision: UInt64? = nil,
        conversationMetadata: [String: UsageConversationMetadata] = [:],
        skippedBusySummaryDBs: Int = 0,
        corruptedDatabases: Int = 0,
        protobufDecodeFailures: Int = 0,
        incrementalDatabaseReads: Int = 0,
        incrementalTranscriptReads: Int = 0,
        isPartialHydration: Bool = false
    ) {
        self.turns = turns
        self.scannedDatabases = scannedDatabases
        self.scannedTranscripts = scannedTranscripts
        self.skippedBusyDatabases = skippedBusyDatabases
        self.skippedBusySummaryDBs = skippedBusySummaryDBs
        self.cacheHits = cacheHits
        self.collectedAt = collectedAt
        self.contentRevision = contentRevision
        self.conversationMetadata = conversationMetadata
        self.corruptedDatabases = corruptedDatabases
        self.protobufDecodeFailures = protobufDecodeFailures
        self.incrementalDatabaseReads = incrementalDatabaseReads
        self.incrementalTranscriptReads = incrementalTranscriptReads
        self.isPartialHydration = isPartialHydration
    }
}

/// Typed error surface for `AntigravityUsageCollector`, mapped cleanly to `UsageScanErrorKind`.
public enum AntigravityUsageCollectorError: LocalizedError, Sendable, Equatable {
    case directoryUnavailable(String)
    case permissionDenied(String)
    case storageCorrupted(String)
    case ioFailure(String)

    public var scanErrorKind: UsageScanErrorKind {
        switch self {
        case .directoryUnavailable:
            return .directoryUnavailable
        case .permissionDenied:
            return .permissionDenied
        case .storageCorrupted:
            return .storageCorrupted
        case .ioFailure:
            return .ioFailure
        }
    }

    public var errorDescription: String? {
        switch self {
        case .directoryUnavailable(let detail):
            return "Usage telemetry directory unavailable: \(detail)"
        case .permissionDenied(let detail):
            return "Permission denied accessing usage telemetry: \(detail)"
        case .storageCorrupted(let detail):
            return "Usage telemetry storage validation failed: \(detail)"
        case .ioFailure(let detail):
            return "Usage telemetry I/O failure: \(detail)"
        }
    }
}

/// Zero-write, host-safe local Antigravity telemetry collector.
///
/// Collects price-free `RawUsageTurn` records from two complementary sources:
/// - **Path A (SQLite WAL + Protobuf)**: `<root>/conversations/*.db`.
///   Enforces `lstat` symlink/non-regular rejection, `256 MiB` DB+WAL size budget, `4 MiB` BLOB budget,
///   pre-`lstat` branching (`?mode=ro&immutable=1` ONLY when neither `-wal` nor `-shm` exists, verified
///   before/after for host wakeup; normal `SQLITE_OPEN_READONLY` with `<2ms` copy-out + immediate
///   `ROLLBACK`/`sqlite3_close_v2` when `-wal` or `-shm` exists), and Protobuf decoding strictly outside
///   the SQLite lock.
/// - **Path B (JSONL Streaming)**: `<root>/brain/<conv_id>/.system_generated/logs/transcript_full.jsonl`
///   (fallback `transcript.jsonl`). Opens with `O_RDONLY | O_NOFOLLOW | O_NONBLOCK`, verifies `fstat`
///   `S_IFREG`, streams in `64 KiB` chunks with UTF-8 byte pre-filtering (`"PLANNER_RESPONSE"` and `"DONE"`)
///   before `JSONDecoder`, and deduplicates against Path A by `TurnKey(conversationID, stepIndex)`
///   with Path A strictly winning.
///
/// Persists ONLY price-free raw turns in an incremental ACID SQLite WAL cache (`usage-cache.sqlite`,
/// `schemaVersion = 5`) keyed by composite WAL fingerprint `(dbInode, dbMtimeNs, dbSize, walMtimeNs, walSize)`
/// for DBs and `(inode, mtimeNs, size)` for JSONL transcripts.
public actor AntigravityUsageCollector {
    public static let cacheSchemaVersion: Int = 5
    public static let maxDatabaseBudgetBytes: Int64 = 256 * 1024 * 1024
    public static let maxTranscriptBudgetBytes: Int64 = 256 * 1024 * 1024
    public static let maxBlobSizeBytes: Int = ProtobufWireReader.maxBlobSize
    public static let streamingChunkSize: Int = 64 * 1024
    private static let maxJSONLLineBytes: Int = 8 * 1024 * 1024
    private static let sqliteBusyTimeoutMs: Int32 = 50
    private static let maxGenMetadataChunkSize: Int = 500
    private static let busyRetryBaseDelaysMs: [UInt64] = [20, 60]

    private static let logger = Logger(subsystem: "dev.himalaya.infra", category: "AntigravityUsageCollector")
    private static let plannerResponseBytes: [UInt8] = Array("PLANNER_RESPONSE".utf8)
    private static let doneBytes: [UInt8] = Array("DONE".utf8)
    private static let userInputBytes: [UInt8] = Array("USER_INPUT".utf8)
    private static let modelSelectionBytes: [UInt8] = Array("Model Selection".utf8)
    private static let iso8601FractionalStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private static let iso8601WholeStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: false)

    public nonisolated let roots: [URL]
    public nonisolated let cacheFileURL: URL?

    private struct DeduplicatedSnapshotCache {
        let liveDBKeys: Set<String>
        let liveTranscriptKeys: Set<String>
        let liveSummaryDBKeys: Set<String>
        let revision: UInt64
        let turns: [RawUsageTurn]
        let conversationMetadata: [String: UsageConversationMetadata]
        let hadBusySources: Bool
    }

    private struct NegativeCacheKey: Equatable, Sendable {
        let inode: UInt64
        let mtimeNs: Int64
        let ctimeNs: Int64
        let size: Int64
        let walInode: UInt64?
        let walMtimeNs: Int64?
        let walCtimeNs: Int64?
        let walSize: Int64?
        let shmExists: Bool
    }

    private enum NegativeCacheKind: Sendable {
        case corruptedDatabase
        case oversizedDatabase
        case skippedTranscript
        case oversizedTranscript
    }

    private struct NegativeCacheEntry: Sendable {
        let key: NegativeCacheKey
        let kind: NegativeCacheKind
        let reason: String
    }

    private struct DatabaseCursorSignature: Equatable, Sendable {
        let idxSum: Int64
        let metadataBytesSum: Int64
    }

    private var cacheStore: UsageSQLiteCacheStore?
    private var inMemoryCache: UsageCacheSnapshot?
    private var inMemoryCursorSignatures: [String: DatabaseCursorSignature] = [:]
    private var lastDeduplicatedSnapshot: DeduplicatedSnapshotCache?
    private var contentRevisionCounter: UInt64 = 0
    private var negativeCache: [String: NegativeCacheEntry] = [:]

    public static func defaultRoots(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> [URL] {
        [
            homeDirectory.appendingPathComponent(".gemini/antigravity", isDirectory: true),
            homeDirectory.appendingPathComponent(".gemini/antigravity-cli", isDirectory: true),
            homeDirectory.appendingPathComponent(".gemini/antigravity-ide", isDirectory: true),
            homeDirectory.appendingPathComponent(".gemini/antigravity-acp", isDirectory: true)
        ]
    }

    public static func defaultCacheFileURL(
        paths: AppSupportPaths = AppSupportPaths()
    ) -> URL {
        paths.rootURL
            .appendingPathComponent("usage", isDirectory: true)
            .appendingPathComponent("usage-cache.sqlite", isDirectory: false)
    }

    /// Creates a new usage collector.
    ///
    /// - Parameters:
    ///   - roots: Antigravity data roots to inspect (defaults to `[~/.gemini/antigravity, ~/.gemini/antigravity-cli, ...]`).
    ///   - cacheFileURL: Optional path for incremental SQLite WAL cache persistence (`usage-cache.sqlite`).
    ///     Pass `nil` to disable all disk cache I/O (recommended for tests and `enableIO == false`).
    public init(
        roots: [URL] = AntigravityUsageCollector.defaultRoots(),
        cacheFileURL: URL? = nil
    ) {
        self.roots = roots
        self.cacheFileURL = cacheFileURL
    }

    /// Executes an incremental local telemetry collection pass across all configured roots.
    public func collect(now: Date = Date()) async throws -> UsageCollectionResult {
        try await collect(now: now, scope: .full)
    }

    /// Executes an incremental local telemetry collection pass across all configured roots with the specified scope.
    public func collect(
        now: Date = Date(),
        scope: UsageCollectionScope
    ) async throws -> UsageCollectionResult {
        try Task.checkCancellation()

        var cache = try loadCacheIfNeeded()
        var delta = UsageCacheDelta()

        // Warm caches already hydrate in <15ms with 100% completeness, so `.recentPriority`
        // automatically upgrades to a normal `.full` pass whenever warm turn entries are present.
        let isWarmCache = (!cache.databases.isEmpty || !cache.transcripts.isEmpty)
            && !(cacheStore?.hasPendingRebuild ?? false)
        let recentCutoffNs: Int64?
        switch scope {
        case .full:
            recentCutoffNs = nil
        case .recentPriority(let windowSeconds):
            recentCutoffNs = isWarmCache ? nil : Self.recentCutoffNanoseconds(now: now, windowSeconds: windowSeconds)
        }
        var deferredColdSources = 0

        var discoveredDBs: [DiscoveredDatabase] = []
        var discoveredTranscripts: [DiscoveredTranscript] = []
        var discoveredSummaryDBs: [DiscoveredSummaryDB] = []
        var permissionDeniedPath: String?

        for root in roots {
            try Task.checkCancellation()
            let rootDiscovery = discoverSources(in: root)
            if let denied = rootDiscovery.permissionDeniedPath, permissionDeniedPath == nil {
                permissionDeniedPath = denied
            }
            discoveredDBs.append(contentsOf: rootDiscovery.databases)
            discoveredTranscripts.append(contentsOf: rootDiscovery.transcripts)
            if let summaryDB = rootDiscovery.summaryDatabase {
                discoveredSummaryDBs.append(summaryDB)
            }
        }

        if discoveredDBs.isEmpty, discoveredTranscripts.isEmpty, let deniedPath = permissionDeniedPath {
            throw AntigravityUsageCollectorError.permissionDenied(deniedPath)
        }

        discoveredDBs.sort { $0.url.path < $1.url.path }
        discoveredTranscripts.sort { $0.url.path < $1.url.path }
        discoveredSummaryDBs.sort { $0.url.path < $1.url.path }

        var scannedDatabases = 0
        var scannedTranscripts = 0
        var skippedBusyDatabases = 0
        var skippedBusySummaryDBs = 0
        var cacheHits = 0
        var corruptedDatabases = 0
        var protobufDecodeFailures = 0
        var incrementalDatabaseReads = 0
        var incrementalTranscriptReads = 0
        var turnsContentChanged = false
        var summariesContentChanged = false

        var liveDBKeys: Set<String> = []
        liveDBKeys.reserveCapacity(discoveredDBs.count)
        var discoveredDBConvIDs: Set<String> = []
        discoveredDBConvIDs.reserveCapacity(discoveredDBs.count)

        var liveTranscriptKeys: Set<String> = []
        liveTranscriptKeys.reserveCapacity(discoveredTranscripts.count)

        var seenNegativeCacheKeys: Set<String> = []
        var collectedTurns: [RawUsageTurn] = []

        enum ScanWorkItem: Sendable {
            case database(
                index: Int,
                db: DiscoveredDatabase,
                pathKey: String,
                preflight: DatabasePreflight,
                cursor: DatabaseCursorContext?
            )
            case transcript(
                index: Int,
                transcript: DiscoveredTranscript,
                pathKey: String,
                negativeKey: NegativeCacheKey,
                incremental: TranscriptIncrementalContext?
            )
        }

        enum ScanWorkOutcome: Sendable {
            case database(
                index: Int,
                db: DiscoveredDatabase,
                pathKey: String,
                preflight: DatabasePreflight,
                outcome: DatabaseReadOutcome
            )
            case transcript(
                index: Int,
                transcript: DiscoveredTranscript,
                pathKey: String,
                negativeKey: NegativeCacheKey,
                previousPrunedByDBConvID: String?,
                outcome: TranscriptReadOutcome
            )
        }

        var workItems: [ScanWorkItem] = []

        // MARK: Path A Preflight & Warm Cache Check — SQLite WAL + Protobuf
        var dbCachedEntriesByIndex: [Int: (db: DiscoveredDatabase, entry: UsageCachedDatabaseEntry)] = [:]
        var dbNegativeCachedTurnsByIndex: [Int: [RawUsageTurn]] = [:]
        var unhealthyPathAConvIDs: Set<String> = []

        for (index, db) in discoveredDBs.enumerated() {
            try Task.checkCancellation()
            let pathKey = db.url.standardizedFileURL.path

            switch Self.preflightDatabase(at: db.url) {
            case .ignored:
                continue

            case .oversized(let dbStat, let walStat, let shmExists, let combinedSize):
                let negKey = Self.makeNegativeKey(dbStat: dbStat, walStat: walStat, shmExists: shmExists)
                seenNegativeCacheKeys.insert(pathKey)
                unhealthyPathAConvIDs.insert(db.conversationID)
                if let existing = negativeCache[pathKey], existing.key == negKey {
                    continue
                }
                let reason = "db+wal=\(combinedSize) exceeds \(Self.maxDatabaseBudgetBytes)"
                Self.logger.warning(
                    "Skipped oversized SQLite DB \(db.url.lastPathComponent, privacy: .public): \(reason, privacy: .public)"
                )
                negativeCache[pathKey] = NegativeCacheEntry(
                    key: negKey,
                    kind: .oversizedDatabase,
                    reason: reason
                )
                continue

            case .ready(let preflight):
                if let cutoffNs = recentCutoffNs, cache.databases[pathKey] == nil {
                    let effectiveMtimeNs = max(preflight.dbStat.mtimeNs, preflight.walStat?.mtimeNs ?? Int64.min)
                    if effectiveMtimeNs < cutoffNs {
                        deferredColdSources += 1
                        continue
                    }
                }

                liveDBKeys.insert(pathKey)
                discoveredDBConvIDs.insert(db.conversationID)

                let negKey = Self.makeNegativeKey(
                    dbStat: preflight.dbStat,
                    walStat: preflight.walStat,
                    shmExists: preflight.shmExists
                )
                if let existingNeg = negativeCache[pathKey] {
                    if existingNeg.key == negKey {
                        seenNegativeCacheKeys.insert(pathKey)
                        unhealthyPathAConvIDs.insert(db.conversationID)
                        if existingNeg.kind == .corruptedDatabase {
                            corruptedDatabases += 1
                        }
                        if let cached = cache.databases[pathKey] {
                            dbNegativeCachedTurnsByIndex[index] = cached.turns
                        }
                        continue
                    } else {
                        negativeCache.removeValue(forKey: pathKey)
                    }
                }

                if let cached = cache.databases[pathKey], cached.fingerprint == preflight.fingerprint {
                    cacheHits += 1
                    dbCachedEntriesByIndex[index] = (db, cached)
                    continue
                }

                var cursor: DatabaseCursorContext?
                if let cached = cache.databases[pathKey],
                   cached.fingerprint.dbInode == preflight.fingerprint.dbInode,
                   !cached.isForeign,
                   let prevCompletedCount = cached.completedStepCount,
                   let prevSignature = inMemoryCursorSignatures[pathKey] {
                    if prevCompletedCount == 0 && cached.maxStepIndex == nil {
                        cursor = DatabaseCursorContext(
                            cachedTurns: cached.turns,
                            prevMaxStepIndex: nil,
                            prevCompletedCount: 0,
                            prevSignature: prevSignature
                        )
                    } else if prevCompletedCount > 0, let prevMax = cached.maxStepIndex {
                        cursor = DatabaseCursorContext(
                            cachedTurns: cached.turns,
                            prevMaxStepIndex: prevMax,
                            prevCompletedCount: prevCompletedCount,
                            prevSignature: prevSignature
                        )
                    }
                }

                workItems.append(
                    .database(
                        index: index,
                        db: db,
                        pathKey: pathKey,
                        preflight: preflight,
                        cursor: cursor
                    )
                )
            }
        }

        // MARK: Path B Preflight & Warm Cache Check — JSONL Streaming 64 KiB Pre-Filter
        var transcriptCachedEntriesByIndex: [Int: (
            transcript: DiscoveredTranscript,
            pathKey: String,
            negativeKey: NegativeCacheKey,
            entry: UsageCachedTranscriptEntry
        )] = [:]
        var transcriptNegativeCachedTurnsByIndex: [Int: [RawUsageTurn]] = [:]

        for (index, transcript) in discoveredTranscripts.enumerated() {
            try Task.checkCancellation()
            let pathKey = transcript.url.standardizedFileURL.path

            switch Self.preflightTranscript(at: transcript.url) {
            case .ignored:
                continue

            case .oversized(let statSnap):
                let negKey = Self.makeNegativeKey(stat: statSnap)
                seenNegativeCacheKeys.insert(pathKey)
                if let existing = negativeCache[pathKey], existing.key == negKey {
                    continue
                }
                let reason = "Transcript exceeds 256 MiB budget (\(statSnap.size) bytes)"
                Self.logger.warning(
                    "Skipped oversized transcript at \(transcript.url.path, privacy: .private): \(statSnap.size, privacy: .public) bytes"
                )
                negativeCache[pathKey] = NegativeCacheEntry(
                    key: negKey,
                    kind: .oversizedTranscript,
                    reason: reason
                )
                continue

            case .ready(let initialFingerprint, let ctimeNs):
                if let cutoffNs = recentCutoffNs,
                   cache.transcripts[pathKey] == nil,
                   initialFingerprint.mtimeNs < cutoffNs {
                    deferredColdSources += 1
                    continue
                }

                liveTranscriptKeys.insert(pathKey)
                let negKey = NegativeCacheKey(
                    inode: initialFingerprint.inode,
                    mtimeNs: initialFingerprint.mtimeNs,
                    ctimeNs: ctimeNs,
                    size: initialFingerprint.size,
                    walInode: nil,
                    walMtimeNs: nil,
                    walCtimeNs: nil,
                    walSize: nil,
                    shmExists: false
                )

                if let existingNeg = negativeCache[pathKey] {
                    if existingNeg.key == negKey {
                        seenNegativeCacheKeys.insert(pathKey)
                        if let cached = cache.transcripts[pathKey] {
                            transcriptNegativeCachedTurnsByIndex[index] = cached.turns
                        }
                        continue
                    } else {
                        negativeCache.removeValue(forKey: pathKey)
                    }
                }

                if let cached = cache.transcripts[pathKey] {
                    // If this transcript was previously pruned against a Path A DB that is no longer
                    // discovered (deleted or failed preflight), force a full rescan from offset 0.
                    let prunedDBStillDiscovered: Bool
                    if let prunedConv = cached.prunedByDBConversationID {
                        prunedDBStillDiscovered = discoveredDBConvIDs.contains(prunedConv)
                    } else {
                        prunedDBStillDiscovered = true
                    }

                    if prunedDBStillDiscovered && cached.fingerprint == initialFingerprint {
                        cacheHits += 1
                        transcriptCachedEntriesByIndex[index] = (transcript, pathKey, negKey, cached)
                        continue
                    }

                    if prunedDBStillDiscovered,
                       cached.fingerprint.inode == initialFingerprint.inode,
                       initialFingerprint.size >= cached.parsedByteOffset,
                       cached.parsedByteOffset > 0 {
                        let incremental = TranscriptIncrementalContext(
                            cachedTurns: cached.turns,
                            expectedInode: cached.fingerprint.inode,
                            startOffset: cached.parsedByteOffset,
                            initialInheritedModel: cached.lastInheritedModel,
                            previousPrunedByDBConvID: cached.prunedByDBConversationID
                        )
                        workItems.append(
                            .transcript(
                                index: index,
                                transcript: transcript,
                                pathKey: pathKey,
                                negativeKey: negKey,
                                incremental: incremental
                            )
                        )
                        continue
                    }
                }

                workItems.append(
                    .transcript(
                        index: index,
                        transcript: transcript,
                        pathKey: pathKey,
                        negativeKey: negKey,
                        incremental: nil
                    )
                )
            }
        }

        // Execute cold/dirty Path A + Path B reads concurrently via bounded task group (2...6 workers).
        var dbOutcomesByIndex: [Int: (
            db: DiscoveredDatabase,
            pathKey: String,
            preflight: DatabasePreflight,
            outcome: DatabaseReadOutcome
        )] = [:]
        var transcriptOutcomesByIndex: [Int: (
            transcript: DiscoveredTranscript,
            pathKey: String,
            negativeKey: NegativeCacheKey,
            previousPrunedByDBConvID: String?,
            outcome: TranscriptReadOutcome
        )] = [:]

        if workItems.count == 1 {
            try Task.checkCancellation()
            switch workItems[0] {
            case .database(let index, let db, let pathKey, let preflight, let cursor):
                let outcome = try await Self.readDatabaseTurnsWithRetry(
                    at: db.url,
                    conversationID: db.conversationID,
                    clientSurface: db.clientSurface,
                    preflight: preflight,
                    cursor: cursor
                )
                dbOutcomesByIndex[index] = (db, pathKey, preflight, outcome)
            case .transcript(let index, let transcript, let pathKey, let negKey, let incremental):
                let outcome = Self.readTranscriptTurnsStreaming(
                    at: transcript.url,
                    conversationID: transcript.conversationID,
                    clientSurface: transcript.clientSurface,
                    incremental: incremental
                )
                transcriptOutcomesByIndex[index] = (
                    transcript,
                    pathKey,
                    negKey,
                    incremental?.previousPrunedByDBConvID,
                    outcome
                )
            }
        } else if workItems.count > 1 {
            let maxConcurrency = min(max(2, ProcessInfo.processInfo.activeProcessorCount), 6)
            try await withThrowingTaskGroup(of: ScanWorkOutcome.self) { group in
                var nextItem = 0
                let initialBatch = min(maxConcurrency, workItems.count)
                for _ in 0..<initialBatch {
                    let item = workItems[nextItem]
                    nextItem += 1
                    group.addTask {
                        try Task.checkCancellation()
                        switch item {
                        case .database(let index, let db, let pathKey, let preflight, let cursor):
                            let outcome = try await Self.readDatabaseTurnsWithRetry(
                                at: db.url,
                                conversationID: db.conversationID,
                                clientSurface: db.clientSurface,
                                preflight: preflight,
                                cursor: cursor
                            )
                            return .database(
                                index: index,
                                db: db,
                                pathKey: pathKey,
                                preflight: preflight,
                                outcome: outcome
                            )
                        case .transcript(let index, let transcript, let pathKey, let negKey, let incremental):
                            let outcome = Self.readTranscriptTurnsStreaming(
                                at: transcript.url,
                                conversationID: transcript.conversationID,
                                clientSurface: transcript.clientSurface,
                                incremental: incremental
                            )
                            return .transcript(
                                index: index,
                                transcript: transcript,
                                pathKey: pathKey,
                                negativeKey: negKey,
                                previousPrunedByDBConvID: incremental?.previousPrunedByDBConvID,
                                outcome: outcome
                            )
                        }
                    }
                }

                while let completed = try await group.next() {
                    switch completed {
                    case .database(let index, let db, let pathKey, let preflight, let outcome):
                        dbOutcomesByIndex[index] = (db, pathKey, preflight, outcome)
                    case .transcript(let index, let transcript, let pathKey, let negKey, let prevPruned, let outcome):
                        transcriptOutcomesByIndex[index] = (transcript, pathKey, negKey, prevPruned, outcome)
                    }

                    if nextItem < workItems.count {
                        try Task.checkCancellation()
                        let item = workItems[nextItem]
                        nextItem += 1
                        group.addTask {
                            try Task.checkCancellation()
                            switch item {
                            case .database(let index, let db, let pathKey, let preflight, let cursor):
                                let outcome = try await Self.readDatabaseTurnsWithRetry(
                                    at: db.url,
                                    conversationID: db.conversationID,
                                    clientSurface: db.clientSurface,
                                    preflight: preflight,
                                    cursor: cursor
                                )
                                return .database(
                                    index: index,
                                    db: db,
                                    pathKey: pathKey,
                                    preflight: preflight,
                                    outcome: outcome
                                )
                            case .transcript(let index, let transcript, let pathKey, let negKey, let incremental):
                                let outcome = Self.readTranscriptTurnsStreaming(
                                    at: transcript.url,
                                    conversationID: transcript.conversationID,
                                    clientSurface: transcript.clientSurface,
                                    incremental: incremental
                                )
                                return .transcript(
                                    index: index,
                                    transcript: transcript,
                                    pathKey: pathKey,
                                    negativeKey: negKey,
                                    previousPrunedByDBConvID: incremental?.previousPrunedByDBConvID,
                                    outcome: outcome
                                )
                            }
                        }
                    }
                }
            }
        }

        // Merge Path A results strictly in deterministic discoveredDBs order and track healthy Path A coverage.
        var healthyPathATurnKeysByConv: [String: Set<Int>] = [:]
        var pathADBsLostStepsConvIDs: Set<String> = []

        for index in discoveredDBs.indices {
            if let cached = dbCachedEntriesByIndex[index] {
                collectedTurns.append(contentsOf: cached.entry.turns)
                if !cached.entry.isForeign {
                    var stepSet = healthyPathATurnKeysByConv[cached.db.conversationID] ?? []
                    for turn in cached.entry.turns {
                        stepSet.insert(turn.stepIndex)
                    }
                    healthyPathATurnKeysByConv[cached.db.conversationID] = stepSet
                }
                continue
            }
            if let negCachedTurns = dbNegativeCachedTurnsByIndex[index] {
                collectedTurns.append(contentsOf: negCachedTurns)
                continue
            }
            guard let completed = dbOutcomesByIndex[index] else {
                continue
            }
            let db = completed.db
            let pathKey = completed.pathKey
            switch completed.outcome {
            case .success(
                let turns,
                let finalFingerprint,
                let maxStepIndex,
                let completedStepCount,
                let signature,
                let isIncremental,
                let decodeFailures
            ):
                scannedDatabases += 1
                protobufDecodeFailures += decodeFailures
                if isIncremental {
                    incrementalDatabaseReads += 1
                }
                let previousTurns = cache.databases[pathKey]?.turns
                if previousTurns != turns {
                    turnsContentChanged = true
                    if !isIncremental, let prev = previousTurns, !prev.isEmpty {
                        let currentSteps = Set(turns.map(\.stepIndex))
                        if prev.contains(where: { !currentSteps.contains($0.stepIndex) }) {
                            pathADBsLostStepsConvIDs.insert(db.conversationID)
                        }
                    }
                }
                let entry = UsageCachedDatabaseEntry(
                    fingerprint: finalFingerprint,
                    turns: turns,
                    maxStepIndex: maxStepIndex,
                    completedStepCount: completedStepCount,
                    isForeign: false
                )
                cache.databases[pathKey] = entry
                if let signature {
                    inMemoryCursorSignatures[pathKey] = signature
                } else {
                    inMemoryCursorSignatures.removeValue(forKey: pathKey)
                }
                delta.upsertedDatabases[pathKey] = entry
                negativeCache.removeValue(forKey: pathKey)
                collectedTurns.append(contentsOf: turns)

                var stepSet = healthyPathATurnKeysByConv[db.conversationID] ?? []
                for turn in turns {
                    stepSet.insert(turn.stepIndex)
                }
                healthyPathATurnKeysByConv[db.conversationID] = stepSet

            case .foreign(let finalFingerprint):
                scannedDatabases += 1
                if let prev = cache.databases[pathKey], !prev.turns.isEmpty {
                    turnsContentChanged = true
                    pathADBsLostStepsConvIDs.insert(db.conversationID)
                }
                let entry = UsageCachedDatabaseEntry(
                    fingerprint: finalFingerprint,
                    turns: [],
                    maxStepIndex: nil,
                    completedStepCount: nil,
                    isForeign: true
                )
                cache.databases[pathKey] = entry
                inMemoryCursorSignatures.removeValue(forKey: pathKey)
                delta.upsertedDatabases[pathKey] = entry
                negativeCache.removeValue(forKey: pathKey)
                unhealthyPathAConvIDs.insert(db.conversationID)

            case .busy:
                skippedBusyDatabases += 1
                unhealthyPathAConvIDs.insert(db.conversationID)
                Self.logger.warning(
                    "Skipped busy SQLite conversation DB at \(db.url.lastPathComponent, privacy: .public); preserving cached snapshot"
                )
                if let cached = cache.databases[pathKey] {
                    collectedTurns.append(contentsOf: cached.turns)
                }

            case .disappeared:
                // File was removed or failed safety check mid-retry: do NOT falsely flag as corrupted
                // or poison negativeCache; remove from liveDBKeys so stale cache entries prune cleanly.
                liveDBKeys.remove(pathKey)
                inMemoryCursorSignatures.removeValue(forKey: pathKey)
                unhealthyPathAConvIDs.insert(db.conversationID)

            case .unreadable(let reason):
                corruptedDatabases += 1
                unhealthyPathAConvIDs.insert(db.conversationID)
                let negKey = Self.makeNegativeKey(
                    dbStat: completed.preflight.dbStat,
                    walStat: completed.preflight.walStat,
                    shmExists: completed.preflight.shmExists
                )
                seenNegativeCacheKeys.insert(pathKey)
                negativeCache[pathKey] = NegativeCacheEntry(
                    key: negKey,
                    kind: .corruptedDatabase,
                    reason: reason
                )
                Self.logger.warning(
                    "Failed reading SQLite conversation DB \(db.url.lastPathComponent, privacy: .public): \(reason, privacy: .public)"
                )
                if let cached = cache.databases[pathKey] {
                    collectedTurns.append(contentsOf: cached.turns)
                }
            }
        }

        // Remove any conversation with an unhealthy (.busy / .unreadable / .foreign / oversized) Path A DB
        // from healthyPathATurnKeysByConv so redundancy pruning NEVER hides turns when a DB degrades.
        for badConv in unhealthyPathAConvIDs {
            healthyPathATurnKeysByConv.removeValue(forKey: badConv)
        }

        // Recovery pass for Path B transcripts previously pruned against a Path A DB that became unhealthy
        // or lost steps during this pass: invalidate cached entry and rescan from offset 0 so zero turns are lost.
        var transcriptsNeedingFullRescan: [(
            index: Int,
            transcript: DiscoveredTranscript,
            pathKey: String,
            negativeKey: NegativeCacheKey
        )] = []

        for (index, cachedItem) in transcriptCachedEntriesByIndex {
            if let prunedConv = cachedItem.entry.prunedByDBConversationID,
               healthyPathATurnKeysByConv[prunedConv] == nil || pathADBsLostStepsConvIDs.contains(prunedConv) {
                transcriptsNeedingFullRescan.append(
                    (index, cachedItem.transcript, cachedItem.pathKey, cachedItem.negativeKey)
                )
            }
        }
        for (index, outcomeItem) in transcriptOutcomesByIndex {
            if let prevPruned = outcomeItem.previousPrunedByDBConvID,
               case .success(_, _, _, _, let usedIncremental) = outcomeItem.outcome,
               usedIncremental,
               healthyPathATurnKeysByConv[prevPruned] == nil || pathADBsLostStepsConvIDs.contains(prevPruned) {
                transcriptsNeedingFullRescan.append(
                    (index, outcomeItem.transcript, outcomeItem.pathKey, outcomeItem.negativeKey)
                )
            }
        }

        if !transcriptsNeedingFullRescan.isEmpty {
            for item in transcriptsNeedingFullRescan {
                try Task.checkCancellation()
                if transcriptCachedEntriesByIndex.removeValue(forKey: item.index) != nil {
                    cacheHits = max(0, cacheHits - 1)
                }
                let fullOutcome = Self.readTranscriptTurnsStreaming(
                    at: item.transcript.url,
                    conversationID: item.transcript.conversationID,
                    clientSurface: item.transcript.clientSurface,
                    incremental: nil
                )
                transcriptOutcomesByIndex[item.index] = (
                    item.transcript,
                    item.pathKey,
                    item.negativeKey,
                    nil,
                    fullOutcome
                )
            }
        }

        // Merge Path B results strictly in deterministic discoveredTranscripts order.
        for index in discoveredTranscripts.indices {
            if let cachedItem = transcriptCachedEntriesByIndex[index] {
                collectedTurns.append(contentsOf: cachedItem.entry.turns)
                continue
            }
            if let negCachedTurns = transcriptNegativeCachedTurnsByIndex[index] {
                collectedTurns.append(contentsOf: negCachedTurns)
                continue
            }
            guard let completed = transcriptOutcomesByIndex[index] else {
                continue
            }
            let transcript = completed.transcript
            let pathKey = completed.pathKey
            switch completed.outcome {
            case .success(
                let turns,
                let actualFingerprint,
                let newParsedByteOffset,
                let newLastInheritedModel,
                let usedIncremental
            ):
                scannedTranscripts += 1
                if usedIncremental {
                    incrementalTranscriptReads += 1
                }

                // Path A Redundancy Pruning: omit cached Path B turns already covered by a healthy Path A DB.
                let turnsToCache: [RawUsageTurn]
                let newPrunedByDBConvID: String?
                if let healthySteps = healthyPathATurnKeysByConv[transcript.conversationID], !healthySteps.isEmpty {
                    let filtered = turns.filter { !healthySteps.contains($0.stepIndex) }
                    let didPruneThisPass = filtered.count < turns.count
                    turnsToCache = filtered
                    if didPruneThisPass || (usedIncremental && completed.previousPrunedByDBConvID == transcript.conversationID) {
                        newPrunedByDBConvID = transcript.conversationID
                    } else {
                        newPrunedByDBConvID = nil
                    }
                } else {
                    turnsToCache = turns
                    newPrunedByDBConvID = nil
                }

                let previousTurns = cache.transcripts[pathKey]?.turns
                if previousTurns != turnsToCache {
                    turnsContentChanged = true
                }
                let entry = UsageCachedTranscriptEntry(
                    fingerprint: actualFingerprint,
                    turns: turnsToCache,
                    parsedByteOffset: newParsedByteOffset,
                    lastInheritedModel: newLastInheritedModel,
                    prunedByDBConversationID: newPrunedByDBConvID
                )
                cache.transcripts[pathKey] = entry
                delta.upsertedTranscripts[pathKey] = entry
                negativeCache.removeValue(forKey: pathKey)
                collectedTurns.append(contentsOf: turnsToCache)

            case .skipped(let reason):
                seenNegativeCacheKeys.insert(pathKey)
                negativeCache[pathKey] = NegativeCacheEntry(
                    key: completed.negativeKey,
                    kind: .skippedTranscript,
                    reason: reason
                )
                Self.logger.warning(
                    "Skipped transcript \(transcript.url.lastPathComponent, privacy: .public) for \(transcript.conversationID, privacy: .private): \(reason, privacy: .public)"
                )
                if let cached = cache.transcripts[pathKey] {
                    collectedTurns.append(contentsOf: cached.turns)
                }
            }
        }

        // MARK: Path C — Read-Only Conversation Summaries Metadata (`<root>/conversation_summaries.db`)
        var liveSummaryDBKeys: Set<String> = []
        liveSummaryDBKeys.reserveCapacity(discoveredSummaryDBs.count)
        var collectedSummaryRows: [UsageCachedSummaryRow] = []

        for summaryDB in discoveredSummaryDBs {
            try Task.checkCancellation()
            let pathKey = summaryDB.url.standardizedFileURL.path

            switch Self.preflightDatabase(at: summaryDB.url) {
            case .ignored:
                continue

            case .oversized(let dbStat, let walStat, let shmExists, let combinedSize):
                let negKey = Self.makeNegativeKey(dbStat: dbStat, walStat: walStat, shmExists: shmExists)
                seenNegativeCacheKeys.insert(pathKey)
                if let existing = negativeCache[pathKey], existing.key == negKey {
                    continue
                }
                let reason = "db+wal=\(combinedSize) exceeds \(Self.maxDatabaseBudgetBytes)"
                Self.logger.warning(
                    "Skipped oversized conversation_summaries.db \(summaryDB.url.path, privacy: .private): \(reason, privacy: .public)"
                )
                negativeCache[pathKey] = NegativeCacheEntry(
                    key: negKey,
                    kind: .oversizedDatabase,
                    reason: reason
                )
                continue

            case .ready(let preflight):
                liveSummaryDBKeys.insert(pathKey)

                let negKey = Self.makeNegativeKey(
                    dbStat: preflight.dbStat,
                    walStat: preflight.walStat,
                    shmExists: preflight.shmExists
                )
                if let existingNeg = negativeCache[pathKey] {
                    if existingNeg.key == negKey {
                        seenNegativeCacheKeys.insert(pathKey)
                        if existingNeg.kind == .corruptedDatabase {
                            corruptedDatabases += 1
                        }
                        if let cached = cache.conversationSummaries[pathKey] {
                            collectedSummaryRows.append(contentsOf: cached.rows)
                        }
                        continue
                    } else {
                        negativeCache.removeValue(forKey: pathKey)
                    }
                }

                if let cached = cache.conversationSummaries[pathKey], cached.fingerprint == preflight.fingerprint {
                    cacheHits += 1
                    collectedSummaryRows.append(contentsOf: cached.rows)
                    continue
                }

                let summaryOutcome = try await Self.readConversationSummariesWithRetry(
                    at: summaryDB.url,
                    scanRootSurface: summaryDB.clientSurface,
                    preflight: preflight
                )
                switch summaryOutcome {
                case .success(let rows, let finalFingerprint):
                    let previousRows = cache.conversationSummaries[pathKey]?.rows
                    if previousRows != rows {
                        summariesContentChanged = true
                    }
                    let entry = UsageCachedSummaryDBEntry(
                        fingerprint: finalFingerprint,
                        rows: rows
                    )
                    cache.conversationSummaries[pathKey] = entry
                    delta.upsertedSummaries[pathKey] = entry
                    negativeCache.removeValue(forKey: pathKey)
                    collectedSummaryRows.append(contentsOf: rows)

                case .foreign(let finalFingerprint):
                    if let prev = cache.conversationSummaries[pathKey], !prev.rows.isEmpty {
                        summariesContentChanged = true
                    }
                    let entry = UsageCachedSummaryDBEntry(
                        fingerprint: finalFingerprint,
                        rows: []
                    )
                    cache.conversationSummaries[pathKey] = entry
                    delta.upsertedSummaries[pathKey] = entry
                    negativeCache.removeValue(forKey: pathKey)

                case .busy:
                    skippedBusySummaryDBs += 1
                    Self.logger.warning(
                        "Skipped busy conversation_summaries.db at \(summaryDB.url.path, privacy: .private); preserving cached metadata"
                    )
                    if let cached = cache.conversationSummaries[pathKey] {
                        collectedSummaryRows.append(contentsOf: cached.rows)
                    }

                case .disappeared:
                    liveSummaryDBKeys.remove(pathKey)

                case .unreadable(let reason):
                    corruptedDatabases += 1
                    seenNegativeCacheKeys.insert(pathKey)
                    negativeCache[pathKey] = NegativeCacheEntry(
                        key: negKey,
                        kind: .corruptedDatabase,
                        reason: reason
                    )
                    Self.logger.warning(
                        "Failed reading conversation_summaries.db at \(summaryDB.url.path, privacy: .private): \(reason, privacy: .public)"
                    )
                    if let cached = cache.conversationSummaries[pathKey] {
                        collectedSummaryRows.append(contentsOf: cached.rows)
                    }
                }
            }
        }

        let isPartialHydration = deferredColdSources > 0

        // MARK: Prune Deleted Files from Incremental Cache
        // Skip pruning whenever any root or subdirectory hit EACCES/EPERM or during a partial
        // `.recentPriority` pass so transient permission failures or deferred cold files never wipe history.
        if permissionDeniedPath == nil && !isPartialHydration {
            let staleDBKeys = cache.databases.keys.filter { !liveDBKeys.contains($0) }
            if !staleDBKeys.isEmpty {
                for key in staleDBKeys {
                    if let removed = cache.databases.removeValue(forKey: key), !removed.turns.isEmpty {
                        turnsContentChanged = true
                    }
                    inMemoryCursorSignatures.removeValue(forKey: key)
                }
                delta.deletedDatabaseKeys.append(contentsOf: staleDBKeys)
            }

            let staleTranscriptKeys = cache.transcripts.keys.filter { !liveTranscriptKeys.contains($0) }
            if !staleTranscriptKeys.isEmpty {
                for key in staleTranscriptKeys {
                    if let removed = cache.transcripts.removeValue(forKey: key), !removed.turns.isEmpty {
                        turnsContentChanged = true
                    }
                }
                delta.deletedTranscriptKeys.append(contentsOf: staleTranscriptKeys)
            }

            let staleSummaryKeys = cache.conversationSummaries.keys.filter { !liveSummaryDBKeys.contains($0) }
            if !staleSummaryKeys.isEmpty {
                for key in staleSummaryKeys {
                    if let removed = cache.conversationSummaries.removeValue(forKey: key), !removed.rows.isEmpty {
                        summariesContentChanged = true
                    }
                }
                delta.deletedSummaryKeys.append(contentsOf: staleSummaryKeys)
            }

            if !negativeCache.isEmpty {
                let staleNegKeys = negativeCache.keys.filter { !seenNegativeCacheKeys.contains($0) }
                for key in staleNegKeys {
                    negativeCache.removeValue(forKey: key)
                }
            }
        } else if permissionDeniedPath != nil {
            Self.logger.warning(
                "Skipping incremental cache pruning due to permission-denied path \(permissionDeniedPath ?? "", privacy: .private)"
            )
        }

        inMemoryCache = cache
        if let store = cacheStore, (!delta.isEmpty || (!isPartialHydration && store.hasPendingRebuild)) {
            try store.applyDelta(delta, fullSnapshotIfRebuilding: { cache })
        }

        // Snapshot isolation: when 1 DB is busy after retries, its prior cached turns are preserved and
        // its fingerprint is NOT updated (so the next collect() retries it). Avoid wiping or rebuilding
        // `lastDeduplicatedSnapshot` when no healthy content or live key set changed.
        // Never reuse or populate `lastDeduplicatedSnapshot` during a partial cold-start hydration pass.
        let canReuseDeduplicatedSnapshot = !isPartialHydration
            && !turnsContentChanged
            && !summariesContentChanged
            && permissionDeniedPath == nil

        if canReuseDeduplicatedSnapshot,
           let cachedSnap = lastDeduplicatedSnapshot,
           cachedSnap.liveDBKeys == liveDBKeys,
           cachedSnap.liveTranscriptKeys == liveTranscriptKeys,
           cachedSnap.liveSummaryDBKeys == liveSummaryDBKeys {
            return UsageCollectionResult(
                turns: cachedSnap.turns,
                scannedDatabases: scannedDatabases,
                scannedTranscripts: scannedTranscripts,
                skippedBusyDatabases: skippedBusyDatabases,
                cacheHits: cacheHits,
                collectedAt: now,
                contentRevision: cachedSnap.revision,
                conversationMetadata: cachedSnap.conversationMetadata,
                skippedBusySummaryDBs: skippedBusySummaryDBs,
                corruptedDatabases: corruptedDatabases,
                protobufDecodeFailures: protobufDecodeFailures,
                incrementalDatabaseReads: incrementalDatabaseReads,
                incrementalTranscriptReads: incrementalTranscriptReads,
                isPartialHydration: false
            )
        }

        let deduplicated = UsageAggregator.deduplicateTurns(collectedTurns)
        let deduplicatedMetadata = Self.deduplicateConversationSummaries(
            collectedSummaryRows,
            turns: deduplicated
        )
        contentRevisionCounter &+= 1
        if contentRevisionCounter == 0 {
            contentRevisionCounter = 1
        }
        let nextRevision = contentRevisionCounter
        if permissionDeniedPath == nil && !isPartialHydration {
            lastDeduplicatedSnapshot = DeduplicatedSnapshotCache(
                liveDBKeys: liveDBKeys,
                liveTranscriptKeys: liveTranscriptKeys,
                liveSummaryDBKeys: liveSummaryDBKeys,
                revision: nextRevision,
                turns: deduplicated,
                conversationMetadata: deduplicatedMetadata,
                hadBusySources: skippedBusyDatabases > 0 || skippedBusySummaryDBs > 0
            )
        } else {
            lastDeduplicatedSnapshot = nil
        }

        return UsageCollectionResult(
            turns: deduplicated,
            scannedDatabases: scannedDatabases,
            scannedTranscripts: scannedTranscripts,
            skippedBusyDatabases: skippedBusyDatabases,
            cacheHits: cacheHits,
            collectedAt: now,
            contentRevision: nextRevision,
            conversationMetadata: deduplicatedMetadata,
            skippedBusySummaryDBs: skippedBusySummaryDBs,
            corruptedDatabases: corruptedDatabases,
            protobufDecodeFailures: protobufDecodeFailures,
            incrementalDatabaseReads: incrementalDatabaseReads,
            incrementalTranscriptReads: incrementalTranscriptReads,
            isPartialHydration: isPartialHydration
        )
    }

    private static func recentCutoffNanoseconds(now: Date, windowSeconds: TimeInterval) -> Int64? {
        guard windowSeconds.isFinite else { return nil }
        let clampedWindow = max(0, windowSeconds)
        let cutoffSeconds = now.timeIntervalSince1970 - clampedWindow
        guard cutoffSeconds.isFinite else { return nil }
        let wholeSecDouble = floor(cutoffSeconds)
        if wholeSecDouble <= Double(Int64.min / 1_000_000_000) {
            return Int64.min
        }
        if wholeSecDouble >= Double(Int64.max / 1_000_000_000) {
            return Int64.max
        }
        let wholeSec = Int64(wholeSecDouble)
        let fracNs = Int64(min(999_999_999, max(0, (cutoffSeconds - wholeSecDouble) * 1_000_000_000.0)))
        let (secNs, mulOverflow) = wholeSec.multipliedReportingOverflow(by: 1_000_000_000)
        if mulOverflow {
            return wholeSec >= 0 ? Int64.max : Int64.min
        }
        let (sum, addOverflow) = secNs.addingReportingOverflow(fracNs)
        return addOverflow ? (wholeSec >= 0 ? Int64.max : Int64.min) : sum
    }

    /// Resets the in-memory incremental cache and closes the SQLite cache store handle
    /// (does not delete on-disk cache).
    public func resetInMemoryCache() {
        cacheStore?.close()
        cacheStore = nil
        inMemoryCache = nil
        inMemoryCursorSignatures.removeAll()
        lastDeduplicatedSnapshot = nil
        negativeCache.removeAll()
    }

    // MARK: - SQLite URI Escaping (Internal for Direct Testing)

    internal static func makeImmutableReadOnlyURI(forPath path: String) -> String {
        var escaped = ""
        escaped.reserveCapacity(path.count + 16)
        for ch in path {
            switch ch {
            case "%":
                escaped.append("%25")
            case "?":
                escaped.append("%3f")
            case "#":
                escaped.append("%23")
            default:
                escaped.append(ch)
            }
        }
        return "file:\(escaped)?mode=ro&immutable=1"
    }

    // MARK: - Discovery & POSIX Safety Guards

    private struct DiscoveredDatabase: Sendable {
        let url: URL
        let conversationID: String
        let clientSurface: UsageClientSurface
    }

    private struct DiscoveredTranscript: Sendable {
        let url: URL
        let conversationID: String
        let clientSurface: UsageClientSurface
    }

    private struct DiscoveredSummaryDB: Sendable {
        let url: URL
        let clientSurface: UsageClientSurface
    }

    private struct RootDiscoveryResult: Sendable {
        var permissionDeniedPath: String?
        var databases: [DiscoveredDatabase] = []
        var transcripts: [DiscoveredTranscript] = []
        var summaryDatabase: DiscoveredSummaryDB?

        mutating func recordPermissionDenied(_ path: String) {
            if permissionDeniedPath == nil {
                permissionDeniedPath = path
            }
        }
    }

    private enum LStatOutcome {
        case missing
        case regular(FileStatSnapshot)
        case directory
        case rejectedSymlink
        case rejectedNonRegular(mode_t)
        case error(Int32)
    }

    private struct FileStatSnapshot: Equatable, Sendable {
        let inode: UInt64
        let mtimeNs: Int64
        let ctimeNs: Int64
        let size: Int64
    }

    private struct DatabasePreflight: Sendable {
        let dbStat: FileStatSnapshot
        let walStat: FileStatSnapshot?
        let shmExists: Bool

        var fingerprint: UsageDatabaseFingerprint {
            UsageDatabaseFingerprint(
                dbInode: dbStat.inode,
                dbMtimeNs: dbStat.mtimeNs,
                dbSize: dbStat.size,
                walMtimeNs: walStat?.mtimeNs,
                walSize: walStat?.size
            )
        }

        var isIdleWithoutSidecars: Bool {
            walStat == nil && !shmExists
        }
    }

    private enum DatabasePreflightResult: Sendable {
        case ready(DatabasePreflight)
        case oversized(dbStat: FileStatSnapshot, walStat: FileStatSnapshot?, shmExists: Bool, combinedSize: Int64)
        case ignored
    }

    private enum TranscriptPreflightResult: Sendable {
        case ready(UsageTranscriptFingerprint, ctimeNs: Int64)
        case oversized(FileStatSnapshot)
        case ignored
    }

    private static func makeNegativeKey(
        dbStat: FileStatSnapshot,
        walStat: FileStatSnapshot?,
        shmExists: Bool
    ) -> NegativeCacheKey {
        NegativeCacheKey(
            inode: dbStat.inode,
            mtimeNs: dbStat.mtimeNs,
            ctimeNs: dbStat.ctimeNs,
            size: dbStat.size,
            walInode: walStat?.inode,
            walMtimeNs: walStat?.mtimeNs,
            walCtimeNs: walStat?.ctimeNs,
            walSize: walStat?.size,
            shmExists: shmExists
        )
    }

    private static func makeNegativeKey(stat: FileStatSnapshot) -> NegativeCacheKey {
        NegativeCacheKey(
            inode: stat.inode,
            mtimeNs: stat.mtimeNs,
            ctimeNs: stat.ctimeNs,
            size: stat.size,
            walInode: nil,
            walMtimeNs: nil,
            walCtimeNs: nil,
            walSize: nil,
            shmExists: false
        )
    }

    private struct IdleVerificationSnapshot: Equatable, Sendable {
        let dbInode: UInt64
        let dbMtimeNs: Int64
        let dbSize: Int64
        let walExists: Bool
        let shmExists: Bool
    }

    private func discoverSources(in root: URL) -> RootDiscoveryResult {
        var result = RootDiscoveryResult()
        let rootSurface = UsageClientSurface.fromRootName(root.lastPathComponent)

        do {
            try AtomicFileStore.rejectIfSymlink(at: root)
        } catch {
            Self.logger.warning(
                "Rejected symlinked Antigravity root at \(root.path, privacy: .private): \(error.localizedDescription, privacy: .private)"
            )
            return result
        }

        switch Self.lstatPath(root.path) {
        case .directory:
            break
        case .missing:
            return result
        case .error(let code) where code == EACCES || code == EPERM:
            result.recordPermissionDenied(root.path)
            Self.logger.warning("Permission denied inspecting Antigravity root at \(root.path, privacy: .private)")
            return result
        case .rejectedSymlink:
            Self.logger.warning("Rejected symlink at Antigravity root \(root.path, privacy: .private)")
            return result
        default:
            return result
        }

        // 0. Discover optional <root>/conversation_summaries.db (graceful non-fatal skip if absent/symlink/non-regular)
        let summaryDBURL = root.appendingPathComponent("conversation_summaries.db", isDirectory: false)
        switch Self.lstatPath(summaryDBURL.path) {
        case .regular:
            result.summaryDatabase = DiscoveredSummaryDB(url: summaryDBURL, clientSurface: rootSurface)
        case .rejectedSymlink, .rejectedNonRegular:
            Self.logger.warning("Rejected symlink/non-regular conversation_summaries.db at \(summaryDBURL.path, privacy: .private)")
        case .missing, .directory:
            break
        case .error(let code):
            Self.logger.warning("lstat failed on conversation_summaries.db at \(summaryDBURL.path, privacy: .private): errno=\(code, privacy: .public)")
        }

        // 1. Discover <root>/conversations/*.db
        let conversationsDir = root.appendingPathComponent("conversations", isDirectory: true)
        switch Self.lstatPath(conversationsDir.path) {
        case .directory:
            do {
                let entries = try FileManager.default.contentsOfDirectory(
                    at: conversationsDir,
                    includingPropertiesForKeys: nil,
                    options: []
                )
                for entry in entries {
                    let name = entry.lastPathComponent
                    guard !name.hasPrefix("."), entry.pathExtension.lowercased() == "db" else {
                        continue
                    }
                    let conversationID = entry.deletingPathExtension().lastPathComponent
                    guard !conversationID.isEmpty else { continue }
                    result.databases.append(
                        DiscoveredDatabase(url: entry, conversationID: conversationID, clientSurface: rootSurface)
                    )
                }
            } catch {
                if Self.isPermissionDeniedError(error) {
                    result.recordPermissionDenied(conversationsDir.path)
                }
                Self.logger.warning(
                    "Failed enumerating conversations directory \(conversationsDir.path, privacy: .private): \(error.localizedDescription, privacy: .private)"
                )
            }
        case .rejectedSymlink:
            Self.logger.warning("Rejected symlinked conversations directory at \(conversationsDir.path, privacy: .private)")
        case .error(let code) where code == EACCES || code == EPERM:
            result.recordPermissionDenied(conversationsDir.path)
            Self.logger.warning("Permission denied inspecting \(conversationsDir.path, privacy: .private)")
        default:
            break
        }

        // 2. Discover <root>/brain/<conv_id>/.system_generated/logs/transcript_full.jsonl (fallback transcript.jsonl)
        let brainDir = root.appendingPathComponent("brain", isDirectory: true)
        switch Self.lstatPath(brainDir.path) {
        case .directory:
            do {
                let convDirs = try FileManager.default.contentsOfDirectory(
                    at: brainDir,
                    includingPropertiesForKeys: nil,
                    options: []
                )
                for convDir in convDirs {
                    let convID = convDir.lastPathComponent
                    guard !convID.hasPrefix("."), !convID.isEmpty else { continue }
                    switch Self.lstatPath(convDir.path) {
                    case .directory:
                        break
                    case .rejectedSymlink:
                        Self.logger.warning("Rejected symlinked brain session directory \(convID, privacy: .private)")
                        continue
                    case .error(let code) where code == EACCES || code == EPERM:
                        result.recordPermissionDenied(convDir.path)
                        continue
                    default:
                        continue
                    }
                    let sysGenDir = convDir.appendingPathComponent(".system_generated", isDirectory: true)
                    switch Self.lstatPath(sysGenDir.path) {
                    case .directory:
                        break
                    case .error(let code) where code == EACCES || code == EPERM:
                        result.recordPermissionDenied(sysGenDir.path)
                        continue
                    default:
                        continue
                    }
                    let logsDir = sysGenDir.appendingPathComponent("logs", isDirectory: true)
                    switch Self.lstatPath(logsDir.path) {
                    case .directory:
                        break
                    case .error(let code) where code == EACCES || code == EPERM:
                        result.recordPermissionDenied(logsDir.path)
                        continue
                    default:
                        continue
                    }

                    let fullURL = logsDir.appendingPathComponent("transcript_full.jsonl", isDirectory: false)
                    let fullStat = Self.lstatPath(fullURL.path)
                    switch fullStat {
                    case .regular:
                        result.transcripts.append(
                            DiscoveredTranscript(url: fullURL, conversationID: convID, clientSurface: rootSurface)
                        )
                    case .rejectedSymlink, .rejectedNonRegular:
                        Self.logger.warning(
                            "Rejected non-regular/symlink transcript_full.jsonl for \(convID, privacy: .private)"
                        )
                    case .error(let code) where code == EACCES || code == EPERM:
                        result.recordPermissionDenied(fullURL.path)
                    case .missing:
                        let compactURL = logsDir.appendingPathComponent("transcript.jsonl", isDirectory: false)
                        switch Self.lstatPath(compactURL.path) {
                        case .regular:
                            result.transcripts.append(
                                DiscoveredTranscript(url: compactURL, conversationID: convID, clientSurface: rootSurface)
                            )
                        case .rejectedSymlink, .rejectedNonRegular:
                            Self.logger.warning(
                                "Rejected non-regular/symlink transcript.jsonl for \(convID, privacy: .private)"
                            )
                        case .error(let code) where code == EACCES || code == EPERM:
                            result.recordPermissionDenied(compactURL.path)
                        default:
                            break
                        }
                    default:
                        break
                    }
                }
            } catch {
                if Self.isPermissionDeniedError(error) {
                    result.recordPermissionDenied(brainDir.path)
                }
                Self.logger.warning(
                    "Failed enumerating brain directory \(brainDir.path, privacy: .private): \(error.localizedDescription, privacy: .private)"
                )
            }
        case .rejectedSymlink:
            Self.logger.warning("Rejected symlinked brain directory at \(brainDir.path, privacy: .private)")
        case .error(let code) where code == EACCES || code == EPERM:
            result.recordPermissionDenied(brainDir.path)
            Self.logger.warning("Permission denied inspecting \(brainDir.path, privacy: .private)")
        default:
            break
        }

        return result
    }

    private static func isPermissionDeniedError(_ error: any Error) -> Bool {
        var current: NSError? = error as NSError
        var depth = 0
        while let nsErr = current, depth < 4 {
            depth += 1
            if nsErr.domain == NSCocoaErrorDomain && nsErr.code == NSFileReadNoPermissionError {
                return true
            }
            if nsErr.domain == NSPOSIXErrorDomain && (nsErr.code == Int(EACCES) || nsErr.code == Int(EPERM)) {
                return true
            }
            current = nsErr.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return false
    }

    private static func preflightDatabase(at dbURL: URL) -> DatabasePreflightResult {
        do {
            try AtomicFileStore.rejectIfSymlink(at: dbURL)
        } catch {
            Self.logger.warning(
                "Rejected DB with symlink ancestor at \(dbURL.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .private)"
            )
            return .ignored
        }

        let dbStat: FileStatSnapshot
        switch Self.lstatPath(dbURL.path) {
        case .regular(let snap):
            dbStat = snap
        case .rejectedSymlink:
            Self.logger.warning("Rejected symlinked SQLite DB at \(dbURL.lastPathComponent, privacy: .public)")
            return .ignored
        case .rejectedNonRegular(let mode):
            Self.logger.warning(
                "Rejected non-regular SQLite DB at \(dbURL.lastPathComponent, privacy: .public) (mode=\(mode, privacy: .public))"
            )
            return .ignored
        case .missing:
            return .ignored
        case .directory:
            return .ignored
        case .error(let code):
            Self.logger.warning(
                "lstat failed on SQLite DB \(dbURL.lastPathComponent, privacy: .public): errno=\(code, privacy: .public)"
            )
            return .ignored
        }

        let walPath = dbURL.path + "-wal"
        let walStat: FileStatSnapshot?
        switch Self.lstatPath(walPath) {
        case .missing:
            walStat = nil
        case .regular(let snap):
            walStat = snap
        case .rejectedSymlink:
            Self.logger.warning("Rejected symlinked SQLite WAL sidecar for \(dbURL.lastPathComponent, privacy: .public)")
            return .ignored
        case .rejectedNonRegular(let mode):
            Self.logger.warning(
                "Rejected non-regular SQLite WAL sidecar for \(dbURL.lastPathComponent, privacy: .public) (mode=\(mode, privacy: .public))"
            )
            return .ignored
        case .directory:
            Self.logger.warning("Rejected directory SQLite WAL sidecar for \(dbURL.lastPathComponent, privacy: .public)")
            return .ignored
        case .error(let code):
            Self.logger.warning(
                "lstat failed on SQLite WAL sidecar for \(dbURL.lastPathComponent, privacy: .public): errno=\(code, privacy: .public)"
            )
            return .ignored
        }

        let shmPath = dbURL.path + "-shm"
        let shmExists: Bool
        switch Self.lstatPath(shmPath) {
        case .missing:
            shmExists = false
        case .regular:
            shmExists = true
        case .rejectedSymlink:
            Self.logger.warning("Rejected symlinked SQLite SHM sidecar for \(dbURL.lastPathComponent, privacy: .public)")
            return .ignored
        case .rejectedNonRegular(let mode):
            Self.logger.warning(
                "Rejected non-regular SQLite SHM sidecar for \(dbURL.lastPathComponent, privacy: .public) (mode=\(mode, privacy: .public))"
            )
            return .ignored
        case .directory:
            Self.logger.warning("Rejected directory SQLite SHM sidecar for \(dbURL.lastPathComponent, privacy: .public)")
            return .ignored
        case .error(let code):
            Self.logger.warning(
                "lstat failed on SQLite SHM sidecar for \(dbURL.lastPathComponent, privacy: .public): errno=\(code, privacy: .public)"
            )
            return .ignored
        }

        let walSize = walStat?.size ?? 0
        let (combinedSize, overflow) = dbStat.size.addingReportingOverflow(walSize)
        guard !overflow, combinedSize <= Self.maxDatabaseBudgetBytes else {
            return .oversized(
                dbStat: dbStat,
                walStat: walStat,
                shmExists: shmExists,
                combinedSize: overflow ? Int64.max : combinedSize
            )
        }

        return .ready(DatabasePreflight(dbStat: dbStat, walStat: walStat, shmExists: shmExists))
    }

    private static func captureIdleVerification(at dbURL: URL) -> IdleVerificationSnapshot? {
        guard case .regular(let dbStat) = Self.lstatPath(dbURL.path) else {
            return nil
        }
        let walExists: Bool
        switch Self.lstatPath(dbURL.path + "-wal") {
        case .missing: walExists = false
        default: walExists = true
        }
        let shmExists: Bool
        switch Self.lstatPath(dbURL.path + "-shm") {
        case .missing: shmExists = false
        default: shmExists = true
        }
        return IdleVerificationSnapshot(
            dbInode: dbStat.inode,
            dbMtimeNs: dbStat.mtimeNs,
            dbSize: dbStat.size,
            walExists: walExists,
            shmExists: shmExists
        )
    }

    private static func preflightTranscript(at url: URL) -> TranscriptPreflightResult {
        do {
            try AtomicFileStore.rejectIfSymlink(at: url)
        } catch {
            Self.logger.warning(
                "Rejected transcript with symlink ancestor at \(url.path, privacy: .private): \(error.localizedDescription, privacy: .private)"
            )
            return .ignored
        }

        switch Self.lstatPath(url.path) {
        case .regular(let snap):
            guard snap.size <= Self.maxTranscriptBudgetBytes else {
                return .oversized(snap)
            }
            return .ready(
                UsageTranscriptFingerprint(inode: snap.inode, mtimeNs: snap.mtimeNs, size: snap.size),
                ctimeNs: snap.ctimeNs
            )
        case .rejectedSymlink:
            Self.logger.warning("Rejected symlinked transcript at \(url.path, privacy: .private)")
            return .ignored
        case .rejectedNonRegular(let mode):
            Self.logger.warning(
                "Rejected non-regular transcript at \(url.path, privacy: .private) (mode=\(mode, privacy: .public))"
            )
            return .ignored
        case .missing, .directory:
            return .ignored
        case .error(let code):
            Self.logger.warning("lstat failed on transcript \(url.path, privacy: .private): errno=\(code, privacy: .public)")
            return .ignored
        }
    }

    private static func lstatPath(_ path: String) -> LStatOutcome {
        var st = stat()
        if lstat(path, &st) != 0 {
            let err = errno
            if err == ENOENT || err == ENOTDIR {
                return .missing
            }
            return .error(err)
        }
        let fileType = st.st_mode & S_IFMT
        switch fileType {
        case S_IFREG:
            return .regular(makeStatSnapshot(st))
        case S_IFDIR:
            return .directory
        case S_IFLNK:
            return .rejectedSymlink
        default:
            return .rejectedNonRegular(fileType)
        }
    }

    private static func timespecToNanoseconds(_ ts: timespec) -> Int64 {
        let sec = Int64(ts.tv_sec)
        let nsec = Int64(ts.tv_nsec)
        let (secNs, mulOverflow) = sec.multipliedReportingOverflow(by: 1_000_000_000)
        if mulOverflow {
            return sec >= 0 ? Int64.max : Int64.min
        }
        let (sum, addOverflow) = secNs.addingReportingOverflow(nsec)
        return addOverflow ? (sec >= 0 ? Int64.max : Int64.min) : sum
    }

    private static func makeStatSnapshot(_ st: stat) -> FileStatSnapshot {
        FileStatSnapshot(
            inode: UInt64(st.st_ino),
            mtimeNs: timespecToNanoseconds(st.st_mtimespec),
            ctimeNs: timespecToNanoseconds(st.st_ctimespec),
            size: Int64(st.st_size)
        )
    }

    // MARK: - Path A: SQLite Copy-Out, High-Water Cursor & Lock-Free Protobuf Decoding

    private struct DatabaseCursorContext: Sendable {
        let cachedTurns: [RawUsageTurn]
        let prevMaxStepIndex: Int?
        let prevCompletedCount: Int
        let prevSignature: DatabaseCursorSignature
    }

    private struct RawStepBlobRow: Sendable {
        let stepIndex: Int
        let metadataBlob: Data
    }

    private struct RawSQLiteSnapshot: Sendable {
        let steps: [RawStepBlobRow]
        let genMetadata: [Int: Data]
    }

    private enum SQLiteHandleOpenOutcome {
        case opened(OpaquePointer)
        case busy
        case error(String)
    }

    private enum SQLitePhase1Outcome: Sendable {
        case unchanged(maxStepIndex: Int?, completedStepCount: Int, signature: DatabaseCursorSignature)
        case deltaSteps(
            steps: [RawStepBlobRow],
            maxStepIndex: Int?,
            completedStepCount: Int,
            signature: DatabaseCursorSignature
        )
        case fullSnapshot(
            snapshot: RawSQLiteSnapshot,
            maxStepIndex: Int?,
            completedStepCount: Int?,
            signature: DatabaseCursorSignature?
        )
        case foreign
        case busy
        case error(String)
    }

    private enum GenMetadataFetchOutcome: Sendable {
        case found(genMap: [Int: Data], seenIndices: Set<Int>)
        case busy
        case error(String)
    }

    private enum DatabaseReadOutcome: Sendable {
        case success(
            turns: [RawUsageTurn],
            fingerprint: UsageDatabaseFingerprint,
            maxStepIndex: Int?,
            completedStepCount: Int?,
            signature: DatabaseCursorSignature?,
            isIncremental: Bool,
            protobufDecodeFailures: Int
        )
        case foreign(fingerprint: UsageDatabaseFingerprint)
        case busy
        case disappeared
        case unreadable(String)
    }

    private static func readDatabaseTurnsWithRetry(
        at dbURL: URL,
        conversationID: String,
        clientSurface: UsageClientSurface,
        preflight: DatabasePreflight,
        cursor: DatabaseCursorContext?
    ) async throws -> DatabaseReadOutcome {
        var currentPreflight = preflight
        var currentCursor = cursor
        for attempt in 0...Self.busyRetryBaseDelaysMs.count {
            try Task.checkCancellation()
            let outcome = readDatabaseTurns(
                at: dbURL,
                conversationID: conversationID,
                clientSurface: clientSurface,
                preflight: currentPreflight,
                cursor: currentCursor
            )
            guard case .busy = outcome else {
                return outcome
            }
            if attempt < Self.busyRetryBaseDelaysMs.count {
                let baseMs = Self.busyRetryBaseDelaysMs[attempt]
                let jitterMs = UInt64.random(in: 0...10)
                try await Task.sleep(nanoseconds: (baseMs + jitterMs) * 1_000_000)
                try Task.checkCancellation()
                switch preflightDatabase(at: dbURL) {
                case .ready(let refreshed):
                    if refreshed.fingerprint.dbInode != currentPreflight.fingerprint.dbInode {
                        currentCursor = nil
                    }
                    currentPreflight = refreshed
                case .oversized(_, _, _, let combinedSize):
                    return .unreadable("Database exceeded size budget during retry (\(combinedSize) bytes)")
                case .ignored:
                    return .disappeared
                }
            }
        }
        return .busy
    }

    private static func readDatabaseTurns(
        at dbURL: URL,
        conversationID: String,
        clientSurface: UsageClientSurface,
        preflight: DatabasePreflight,
        cursor: DatabaseCursorContext?
    ) -> DatabaseReadOutcome {
        if preflight.isIdleWithoutSidecars {
            // Neither -wal nor -shm exists: open via ?mode=ro&immutable=1 so SQLite creates ZERO sidecar files.
            let before = IdleVerificationSnapshot(
                dbInode: preflight.dbStat.inode,
                dbMtimeNs: preflight.dbStat.mtimeNs,
                dbSize: preflight.dbStat.size,
                walExists: false,
                shmExists: false
            )
            let immutableOutcome = readDatabaseAttempt(
                at: dbURL,
                conversationID: conversationID,
                clientSurface: clientSurface,
                fingerprint: preflight.fingerprint,
                immutable: true,
                cursor: cursor
            )
            let after = captureIdleVerification(at: dbURL)

            if after == before {
                return immutableOutcome
            }

            // Host woke up the DB mid-read (e.g., created -wal/-shm or modified .db): discard immutable snapshot
            // and retry ONCE via normal read-only mode after re-validating symlinks & budget.
            Self.logger.info(
                "Idle DB \(dbURL.lastPathComponent, privacy: .public) changed during immutable read; retrying via normal read-only mode"
            )
            switch preflightDatabase(at: dbURL) {
            case .ready(let refreshedPreflight):
                let retryCursor = (refreshedPreflight.fingerprint.dbInode == preflight.fingerprint.dbInode) ? cursor : nil
                return readDatabaseAttempt(
                    at: dbURL,
                    conversationID: conversationID,
                    clientSurface: clientSurface,
                    fingerprint: refreshedPreflight.fingerprint,
                    immutable: false,
                    cursor: retryCursor
                )
            case .oversized(_, _, _, let combinedSize):
                return .unreadable("Database exceeded size budget during retry (\(combinedSize) bytes)")
            case .ignored:
                return .disappeared
            }
        }

        // -wal or -shm exists: strictly normal read-only mode; NEVER fall back to immutable=1.
        return readDatabaseAttempt(
            at: dbURL,
            conversationID: conversationID,
            clientSurface: clientSurface,
            fingerprint: preflight.fingerprint,
            immutable: false,
            cursor: cursor
        )
    }

    private static func readDatabaseAttempt(
        at dbURL: URL,
        conversationID: String,
        clientSurface: UsageClientSurface,
        fingerprint: UsageDatabaseFingerprint,
        immutable: Bool,
        cursor: DatabaseCursorContext?
    ) -> DatabaseReadOutcome {
        switch copyOutSQLiteIncrementalOrFull(at: dbURL, immutable: immutable, cursor: cursor) {
        case .unchanged(let maxStepIndex, let completedStepCount, let signature):
            // 0-change fast path: 0 blob copies, 0 protobuf decodes.
            let cachedTurns = cursor?.cachedTurns ?? []
            return .success(
                turns: cachedTurns,
                fingerprint: fingerprint,
                maxStepIndex: maxStepIndex,
                completedStepCount: completedStepCount,
                signature: signature,
                isIncremental: true,
                protobufDecodeFailures: 0
            )

        case .deltaSteps(let deltaSteps, let maxStepIndex, let completedStepCount, let signature):
            // Snapshot 1 is already closed; decode delta step metadata strictly outside SQLite locks.
            let stepDecode = decodeStepMetadataBatch(deltaSteps, conversationID: conversationID)
            let genMap: [Int: Data]
            if !stepDecode.neededGenIndices.isEmpty {
                switch copyOutSelectedGenMetadata(
                    at: dbURL,
                    immutable: immutable,
                    neededIndices: stepDecode.neededGenIndices
                ) {
                case .found(let fetchedMap, let seenIndices):
                    guard stepDecode.neededGenIndices.isSubset(of: seenIndices) else {
                        // A referenced gen_metadata row was missing in snapshot 2: fall back cleanly to full read.
                        return readDatabaseFullOnly(
                            at: dbURL,
                            conversationID: conversationID,
                            clientSurface: clientSurface,
                            fingerprint: fingerprint,
                            immutable: immutable
                        )
                    }
                    genMap = fetchedMap

                case .busy:
                    return .busy

                case .error:
                    return readDatabaseFullOnly(
                        at: dbURL,
                        conversationID: conversationID,
                        clientSurface: clientSurface,
                        fingerprint: fingerprint,
                        immutable: immutable
                    )
                }
            } else {
                genMap = [:]
            }

            // Snapshot 2 (if opened) is already closed; decode gen_metadata & merge strictly outside SQLite locks.
            let builtDelta = buildTurns(
                from: stepDecode.decodedSteps,
                genMetadata: genMap,
                conversationID: conversationID,
                clientSurface: clientSurface
            )
            let cachedTurns = cursor?.cachedTurns ?? []
            var mergedByStep: [Int: RawUsageTurn] = [:]
            mergedByStep.reserveCapacity(cachedTurns.count + builtDelta.turns.count)
            for turn in cachedTurns {
                mergedByStep[turn.stepIndex] = turn
            }
            for turn in builtDelta.turns {
                mergedByStep[turn.stepIndex] = turn
            }
            let mergedTurns = mergedByStep.keys.sorted().compactMap { mergedByStep[$0] }
            return .success(
                turns: mergedTurns,
                fingerprint: fingerprint,
                maxStepIndex: maxStepIndex,
                completedStepCount: completedStepCount,
                signature: signature,
                isIncremental: true,
                protobufDecodeFailures: stepDecode.decodeFailures + builtDelta.genDecodeFailures
            )

        case .fullSnapshot(let raw, let maxStepIndex, let completedStepCount, let signature):
            // SQLite handle is already closed; decode all Protobuf blobs strictly outside any SQLite lock.
            let decoded = decodeSQLiteSnapshot(raw, conversationID: conversationID, clientSurface: clientSurface)
            return .success(
                turns: decoded.turns,
                fingerprint: fingerprint,
                maxStepIndex: maxStepIndex,
                completedStepCount: completedStepCount,
                signature: signature,
                isIncremental: false,
                protobufDecodeFailures: decoded.protobufDecodeFailures
            )

        case .foreign:
            return .foreign(fingerprint: fingerprint)

        case .busy:
            return .busy

        case .error(let detail):
            return .unreadable(detail)
        }
    }

    private static func readDatabaseFullOnly(
        at dbURL: URL,
        conversationID: String,
        clientSurface: UsageClientSurface,
        fingerprint: UsageDatabaseFingerprint,
        immutable: Bool
    ) -> DatabaseReadOutcome {
        switch copyOutSQLiteIncrementalOrFull(at: dbURL, immutable: immutable, cursor: nil) {
        case .fullSnapshot(let raw, let maxStepIndex, let completedStepCount, let signature):
            let decoded = decodeSQLiteSnapshot(raw, conversationID: conversationID, clientSurface: clientSurface)
            return .success(
                turns: decoded.turns,
                fingerprint: fingerprint,
                maxStepIndex: maxStepIndex,
                completedStepCount: completedStepCount,
                signature: signature,
                isIncremental: false,
                protobufDecodeFailures: decoded.protobufDecodeFailures
            )
        case .foreign:
            return .foreign(fingerprint: fingerprint)
        case .busy:
            return .busy
        case .error(let detail):
            return .unreadable(detail)
        case .unchanged, .deltaSteps:
            // Unreachable when cursor == nil, fail-closed defensively.
            return .unreadable("Unexpected incremental outcome during full database read")
        }
    }

    private static func openReadOnlySQLiteHandle(
        at dbURL: URL,
        immutable: Bool
    ) -> SQLiteHandleOpenOutcome {
        var db: OpaquePointer?
        let openStatus: Int32
        if immutable {
            let uri = Self.makeImmutableReadOnlyURI(forPath: dbURL.path)
            openStatus = sqlite3_open_v2(
                uri,
                &db,
                SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOMUTEX,
                nil
            )
        } else {
            openStatus = sqlite3_open_v2(
                dbURL.path,
                &db,
                SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX,
                nil
            )
        }

        guard openStatus == SQLITE_OK, let handle = db else {
            let detail = db.flatMap { sqlite3_errmsg($0) }.map { String(cString: $0) } ?? "sqlite_open_v2(\(openStatus))"
            if let db {
                _ = sqlite3_close_v2(db)
            }
            if Self.isBusyOrLocked(openStatus) {
                return .busy
            }
            return .error(detail)
        }

        if !immutable {
            _ = sqlite3_busy_timeout(handle, Self.sqliteBusyTimeoutMs)
        }

        // Bound SQLite's own internal value allocation strictly above maxBlobSizeBytes.
        let sqlLengthLimit = Int32(min(Self.maxBlobSizeBytes + 4096, Int(Int32.max)))
        _ = sqlite3_limit(handle, SQLITE_LIMIT_LENGTH, sqlLengthLimit)
        return .opened(handle)
    }

    private static func copyOutSQLiteIncrementalOrFull(
        at dbURL: URL,
        immutable: Bool,
        cursor: DatabaseCursorContext?
    ) -> SQLitePhase1Outcome {
        let handle: OpaquePointer
        switch openReadOnlySQLiteHandle(at: dbURL, immutable: immutable) {
        case .opened(let opened):
            handle = opened
        case .busy:
            return .busy
        case .error(let detail):
            return .error(detail)
        }

        defer {
            _ = sqlite3_close_v2(handle)
        }

        let beginStatus = sqlite3_exec(handle, "BEGIN DEFERRED", nil, nil, nil)
        guard beginStatus == SQLITE_OK else {
            if Self.isBusyOrLocked(beginStatus) {
                return .busy
            }
            return .error(Self.sqliteErrorString(handle, code: beginStatus))
        }
        defer {
            _ = sqlite3_exec(handle, "ROLLBACK", nil, nil, nil)
        }

        // Inspect `steps` and `gen_metadata` columns inside the deferred read snapshot.
        let stepsSchema = inspectTableColumns(handle, tableName: "steps")
        let stepsColumns: Set<String>
        switch stepsSchema {
        case .columns(let cols):
            stepsColumns = cols
        case .busy:
            return .busy
        case .error(let msg):
            return .error(msg)
        }

        let genSchema = inspectTableColumns(handle, tableName: "gen_metadata")
        let genColumns: Set<String>
        switch genSchema {
        case .columns(let cols):
            genColumns = cols
        case .busy:
            return .busy
        case .error(let msg):
            return .error(msg)
        }

        guard stepsColumns.isSuperset(of: ["idx", "step_type", "metadata"]),
              genColumns.isSuperset(of: ["idx", "data"]) else {
            return .foreign
        }

        let hasStatusColumn = stepsColumns.contains("status")
        let whereClause = hasStatusColumn
            ? "step_type = 15 AND status = 3 AND metadata IS NOT NULL AND typeof(idx) = 'integer' AND idx >= 0"
            : "step_type = 15 AND metadata IS NOT NULL AND typeof(idx) = 'integer' AND idx >= 0"

        // Lightweight aggregate inside the same BEGIN DEFERRED snapshot:
        // drives zero-false-negative 0-change / append cursor checks AND records exact cursor metadata + signature.
        let aggregateSQL = """
        SELECT COUNT(*), MAX(idx),
               COALESCE(SUM(idx & 2147483647), 0),
               COALESCE(SUM(CASE WHEN typeof(metadata) = 'blob' THEN length(metadata) ELSE 0 END), 0)
        FROM main.steps
        WHERE \(whereClause)
        """
        var totalCount = 0
        var totalMaxIdx: Int?
        var currentSignature: DatabaseCursorSignature?
        var cursorMetaValid = false
        do {
            var stmt: OpaquePointer?
            defer {
                if let stmt {
                    _ = sqlite3_finalize(stmt)
                }
            }
            let prepStatus = sqlite3_prepare_v2(handle, aggregateSQL, -1, &stmt, nil)
            guard prepStatus == SQLITE_OK, let aggStmt = stmt else {
                if Self.isBusyOrLocked(prepStatus) {
                    return .busy
                }
                return .error(Self.sqliteErrorString(handle, code: prepStatus))
            }

            let rc = sqlite3_step(aggStmt)
            if rc == SQLITE_ROW {
                let rawCount = sqlite3_column_int64(aggStmt, 0)
                let sigColumnsValid = sqlite3_column_type(aggStmt, 2) == SQLITE_INTEGER
                    && sqlite3_column_type(aggStmt, 3) == SQLITE_INTEGER
                if rawCount >= 0, let exactCount = Int(exactly: rawCount), sigColumnsValid {
                    totalCount = exactCount
                    let idxSum = sqlite3_column_int64(aggStmt, 2)
                    let metaBytesSum = sqlite3_column_int64(aggStmt, 3)
                    if exactCount == 0 {
                        totalMaxIdx = nil
                        currentSignature = DatabaseCursorSignature(idxSum: idxSum, metadataBytesSum: metaBytesSum)
                        cursorMetaValid = true
                    } else if sqlite3_column_type(aggStmt, 1) == SQLITE_INTEGER {
                        let rawMax = sqlite3_column_int64(aggStmt, 1)
                        if rawMax >= 0, let exactMax = Int(exactly: rawMax) {
                            totalMaxIdx = exactMax
                            currentSignature = DatabaseCursorSignature(idxSum: idxSum, metadataBytesSum: metaBytesSum)
                            cursorMetaValid = true
                        }
                    }
                }
            } else if rc != SQLITE_DONE {
                if Self.isBusyOrLocked(rc) {
                    return .busy
                }
                return .error(Self.sqliteErrorString(handle, code: rc))
            }
        }

        // High-Water Cursor Fast Paths (only when aggregate metadata & signature are valid).
        if let cursor, cursorMetaValid, let currentSignature {
            // Fast-path 1: 0-change check (WAL touched by non-usage activity).
            // Verifies COUNT(*), MAX(idx), idxSum, AND metadataBytesSum to defeat same-count delete+insert
            // and in-place metadata length changes.
            if totalCount == cursor.prevCompletedCount && currentSignature == cursor.prevSignature {
                let zeroEmptyMatch = (totalCount == 0 && cursor.prevMaxStepIndex == nil)
                let nonEmptyMatch = (totalCount > 0 && totalMaxIdx != nil && totalMaxIdx == cursor.prevMaxStepIndex)
                if zeroEmptyMatch || nonEmptyMatch {
                    return .unchanged(
                        maxStepIndex: totalMaxIdx,
                        completedStepCount: totalCount,
                        signature: currentSignature
                    )
                }
            }

            // Fast-path 2: Append-only delta steps (idx > prevMaxStepIndex).
            if totalCount > cursor.prevCompletedCount,
               let prevMax = cursor.prevMaxStepIndex,
               let curMax = totalMaxIdx,
               curMax > prevMax {
                let deltaSQL = """
                SELECT idx,
                       CASE WHEN typeof(metadata) = 'blob' THEN length(metadata) ELSE 0 END,
                       CASE WHEN typeof(metadata) = 'blob' AND length(metadata) <= ?1 THEN metadata END
                FROM main.steps
                WHERE \(whereClause) AND idx > ?2
                """
                var deltaSteps: [RawStepBlobRow] = []
                var deltaSQLRowCount = 0
                var deltaIdxSum: Int64 = 0
                var deltaMetaBytesSum: Int64 = 0
                var hasSignatureOverflowOrUnexpectedIdx = false
                do {
                    var stmt: OpaquePointer?
                    defer {
                        if let stmt {
                            _ = sqlite3_finalize(stmt)
                        }
                    }
                    let prepStatus = sqlite3_prepare_v2(handle, deltaSQL, -1, &stmt, nil)
                    guard prepStatus == SQLITE_OK, let stepStmt = stmt else {
                        if Self.isBusyOrLocked(prepStatus) {
                            return .busy
                        }
                        return .error(Self.sqliteErrorString(handle, code: prepStatus))
                    }
                    sqlite3_bind_int64(stepStmt, 1, Int64(Self.maxBlobSizeBytes))
                    sqlite3_bind_int64(stepStmt, 2, Int64(prevMax))

                    while true {
                        let rc = sqlite3_step(stepStmt)
                        if rc == SQLITE_DONE {
                            break
                        }
                        if rc != SQLITE_ROW {
                            if Self.isBusyOrLocked(rc) {
                                return .busy
                            }
                            return .error(Self.sqliteErrorString(handle, code: rc))
                        }

                        guard sqlite3_column_type(stepStmt, 0) == SQLITE_INTEGER else {
                            hasSignatureOverflowOrUnexpectedIdx = true
                            break
                        }
                        let rawIdx = sqlite3_column_int64(stepStmt, 0)
                        guard rawIdx >= 0, let stepIndex = Int(exactly: rawIdx) else {
                            hasSignatureOverflowOrUnexpectedIdx = true
                            break
                        }
                        let declaredBlobLen = sqlite3_column_int64(stepStmt, 1)
                        let (nextIdxSum, idxOverflow) = deltaIdxSum.addingReportingOverflow(rawIdx & 2_147_483_647)
                        let (nextMetaSum, metaOverflow) = deltaMetaBytesSum.addingReportingOverflow(declaredBlobLen)
                        if idxOverflow || metaOverflow {
                            hasSignatureOverflowOrUnexpectedIdx = true
                            break
                        }
                        deltaIdxSum = nextIdxSum
                        deltaMetaBytesSum = nextMetaSum
                        deltaSQLRowCount += 1

                        if declaredBlobLen > Int64(Self.maxBlobSizeBytes) {
                            Self.logger.warning(
                                "Skipped oversized steps.metadata BLOB (\(declaredBlobLen, privacy: .public) bytes) at idx=\(stepIndex, privacy: .public)"
                            )
                            continue
                        }
                        guard sqlite3_column_type(stepStmt, 2) == SQLITE_BLOB else {
                            continue
                        }
                        let actualLen = Int(sqlite3_column_bytes(stepStmt, 2))
                        guard actualLen >= 0, actualLen <= Self.maxBlobSizeBytes else {
                            continue
                        }
                        let blob: Data
                        if actualLen == 0 {
                            blob = Data()
                        } else if let ptr = sqlite3_column_blob(stepStmt, 2) {
                            blob = Data(bytes: ptr, count: actualLen)
                        } else {
                            continue
                        }
                        deltaSteps.append(RawStepBlobRow(stepIndex: stepIndex, metadataBlob: blob))
                    }
                }

                // Strict zero-false-negative invariant: EVERY new row must have idx > prevMax AND the additive
                // (count, idxSum, metadataBytesSum) signature must match aggregateSQL verbatim.
                // If not (delayed historical status=3, simultaneous delete+insert, or in-place mutation),
                // fall straight through to a full DB scan inside this same open snapshot!
                let (expectedIdxSum, totalIdxOverflow) = cursor.prevSignature.idxSum.addingReportingOverflow(deltaIdxSum)
                let (expectedMetaSum, totalMetaOverflow) = cursor.prevSignature.metadataBytesSum.addingReportingOverflow(deltaMetaBytesSum)
                if !hasSignatureOverflowOrUnexpectedIdx
                    && !totalIdxOverflow
                    && !totalMetaOverflow
                    && cursor.prevCompletedCount + deltaSQLRowCount == totalCount
                    && expectedIdxSum == currentSignature.idxSum
                    && expectedMetaSum == currentSignature.metadataBytesSum {
                    return .deltaSteps(
                        steps: deltaSteps,
                        maxStepIndex: curMax,
                        completedStepCount: totalCount,
                        signature: currentSignature
                    )
                }
            }
        }

        // Full DB Scan (cold DB, truncated/mutated DB, delayed historical completion, or signature mismatch).
        let stepsSQL = """
        SELECT idx, length(metadata),
               CASE WHEN typeof(metadata) = 'blob' AND length(metadata) <= ?1 THEN metadata END
        FROM main.steps
        WHERE \(whereClause)
        """

        // 1. Copy out raw `steps` rows (idx, metadata BLOB).
        var rawSteps: [RawStepBlobRow] = []
        do {
            var stmt: OpaquePointer?
            defer {
                if let stmt {
                    _ = sqlite3_finalize(stmt)
                }
            }
            let prepStatus = sqlite3_prepare_v2(handle, stepsSQL, -1, &stmt, nil)
            guard prepStatus == SQLITE_OK, let stepStmt = stmt else {
                if Self.isBusyOrLocked(prepStatus) {
                    return .busy
                }
                return .error(Self.sqliteErrorString(handle, code: prepStatus))
            }
            sqlite3_bind_int64(stepStmt, 1, Int64(Self.maxBlobSizeBytes))

            while true {
                let rc = sqlite3_step(stepStmt)
                if rc == SQLITE_DONE {
                    break
                }
                if rc != SQLITE_ROW {
                    if Self.isBusyOrLocked(rc) {
                        return .busy
                    }
                    return .error(Self.sqliteErrorString(handle, code: rc))
                }

                guard sqlite3_column_type(stepStmt, 0) == SQLITE_INTEGER else {
                    continue
                }
                let rawIdx = sqlite3_column_int64(stepStmt, 0)
                guard rawIdx >= 0, let stepIndex = Int(exactly: rawIdx) else {
                    continue
                }

                let declaredLen = sqlite3_column_int64(stepStmt, 1)
                if declaredLen > Int64(Self.maxBlobSizeBytes) {
                    Self.logger.warning(
                        "Skipped oversized steps.metadata BLOB (\(declaredLen, privacy: .public) bytes) at idx=\(stepIndex, privacy: .public)"
                    )
                    continue
                }

                guard sqlite3_column_type(stepStmt, 2) == SQLITE_BLOB else {
                    continue
                }
                let actualLen = Int(sqlite3_column_bytes(stepStmt, 2))
                guard actualLen >= 0, actualLen <= Self.maxBlobSizeBytes else {
                    continue
                }
                let blob: Data
                if actualLen == 0 {
                    blob = Data()
                } else if let ptr = sqlite3_column_blob(stepStmt, 2) {
                    blob = Data(bytes: ptr, count: actualLen)
                } else {
                    continue
                }
                rawSteps.append(RawStepBlobRow(stepIndex: stepIndex, metadataBlob: blob))
            }
        }

        if rawSteps.isEmpty {
            return .fullSnapshot(
                snapshot: RawSQLiteSnapshot(steps: [], genMetadata: [:]),
                maxStepIndex: cursorMetaValid ? totalMaxIdx : nil,
                completedStepCount: cursorMetaValid ? totalCount : nil,
                signature: cursorMetaValid ? currentSignature : nil
            )
        }

        // 2. Copy out raw `gen_metadata` rows (idx -> data BLOB).
        let genSQL = """
        SELECT idx, length(data),
               CASE WHEN typeof(data) = 'blob' AND length(data) <= ?1 THEN data END
        FROM main.gen_metadata
        WHERE data IS NOT NULL
        """
        var genMap: [Int: Data] = [:]
        genMap.reserveCapacity(rawSteps.count)
        do {
            var stmt: OpaquePointer?
            defer {
                if let stmt {
                    _ = sqlite3_finalize(stmt)
                }
            }
            let prepStatus = sqlite3_prepare_v2(handle, genSQL, -1, &stmt, nil)
            guard prepStatus == SQLITE_OK, let genStmt = stmt else {
                if Self.isBusyOrLocked(prepStatus) {
                    return .busy
                }
                return .error(Self.sqliteErrorString(handle, code: prepStatus))
            }
            sqlite3_bind_int64(genStmt, 1, Int64(Self.maxBlobSizeBytes))

            while true {
                let rc = sqlite3_step(genStmt)
                if rc == SQLITE_DONE {
                    break
                }
                if rc != SQLITE_ROW {
                    if Self.isBusyOrLocked(rc) {
                        return .busy
                    }
                    return .error(Self.sqliteErrorString(handle, code: rc))
                }

                guard sqlite3_column_type(genStmt, 0) == SQLITE_INTEGER else {
                    continue
                }
                let rawIdx = sqlite3_column_int64(genStmt, 0)
                guard rawIdx >= 0, let genIndex = Int(exactly: rawIdx) else {
                    continue
                }

                let declaredLen = sqlite3_column_int64(genStmt, 1)
                if declaredLen > Int64(Self.maxBlobSizeBytes) {
                    Self.logger.warning(
                        "Skipped oversized gen_metadata.data BLOB (\(declaredLen, privacy: .public) bytes) at idx=\(genIndex, privacy: .public)"
                    )
                    continue
                }

                guard sqlite3_column_type(genStmt, 2) == SQLITE_BLOB else {
                    continue
                }
                let actualLen = Int(sqlite3_column_bytes(genStmt, 2))
                guard actualLen > 0, actualLen <= Self.maxBlobSizeBytes else {
                    continue
                }
                if let ptr = sqlite3_column_blob(genStmt, 2) {
                    genMap[genIndex] = Data(bytes: ptr, count: actualLen)
                }
            }
        }

        return .fullSnapshot(
            snapshot: RawSQLiteSnapshot(steps: rawSteps, genMetadata: genMap),
            maxStepIndex: cursorMetaValid ? totalMaxIdx : nil,
            completedStepCount: cursorMetaValid ? totalCount : nil,
            signature: cursorMetaValid ? currentSignature : nil
        )
    }

    private static func copyOutSelectedGenMetadata(
        at dbURL: URL,
        immutable: Bool,
        neededIndices: Set<Int>
    ) -> GenMetadataFetchOutcome {
        guard !neededIndices.isEmpty else {
            return .found(genMap: [:], seenIndices: [])
        }

        let handle: OpaquePointer
        switch openReadOnlySQLiteHandle(at: dbURL, immutable: immutable) {
        case .opened(let opened):
            handle = opened
        case .busy:
            return .busy
        case .error(let detail):
            return .error(detail)
        }

        defer {
            _ = sqlite3_close_v2(handle)
        }

        let beginStatus = sqlite3_exec(handle, "BEGIN DEFERRED", nil, nil, nil)
        guard beginStatus == SQLITE_OK else {
            if Self.isBusyOrLocked(beginStatus) {
                return .busy
            }
            return .error(Self.sqliteErrorString(handle, code: beginStatus))
        }
        defer {
            _ = sqlite3_exec(handle, "ROLLBACK", nil, nil, nil)
        }

        let sortedIndices = neededIndices.sorted()
        var genMap: [Int: Data] = [:]
        genMap.reserveCapacity(sortedIndices.count)
        var seenIndices: Set<Int> = []
        seenIndices.reserveCapacity(sortedIndices.count)

        var start = 0
        while start < sortedIndices.count {
            let end = min(start + Self.maxGenMetadataChunkSize, sortedIndices.count)
            let chunk = sortedIndices[start..<end]
            let placeholders = (0..<chunk.count).map { "?\($0 + 2)" }.joined(separator: ",")
            let sql = """
            SELECT idx, length(data),
                   CASE WHEN typeof(data) = 'blob' AND length(data) <= ?1 THEN data END
            FROM main.gen_metadata
            WHERE data IS NOT NULL AND idx IN (\(placeholders))
            """

            var stmt: OpaquePointer?
            defer {
                if let stmt {
                    _ = sqlite3_finalize(stmt)
                }
            }
            let prepStatus = sqlite3_prepare_v2(handle, sql, -1, &stmt, nil)
            guard prepStatus == SQLITE_OK, let genStmt = stmt else {
                if Self.isBusyOrLocked(prepStatus) {
                    return .busy
                }
                return .error(Self.sqliteErrorString(handle, code: prepStatus))
            }
            sqlite3_bind_int64(genStmt, 1, Int64(Self.maxBlobSizeBytes))
            for (offset, genIdx) in chunk.enumerated() {
                sqlite3_bind_int64(genStmt, Int32(offset + 2), Int64(genIdx))
            }

            while true {
                let rc = sqlite3_step(genStmt)
                if rc == SQLITE_DONE {
                    break
                }
                if rc != SQLITE_ROW {
                    if Self.isBusyOrLocked(rc) {
                        return .busy
                    }
                    return .error(Self.sqliteErrorString(handle, code: rc))
                }

                guard sqlite3_column_type(genStmt, 0) == SQLITE_INTEGER else {
                    continue
                }
                let rawIdx = sqlite3_column_int64(genStmt, 0)
                guard rawIdx >= 0, let genIndex = Int(exactly: rawIdx) else {
                    continue
                }
                seenIndices.insert(genIndex)

                let declaredLen = sqlite3_column_int64(genStmt, 1)
                if declaredLen > Int64(Self.maxBlobSizeBytes) {
                    Self.logger.warning(
                        "Skipped oversized gen_metadata.data BLOB (\(declaredLen, privacy: .public) bytes) at idx=\(genIndex, privacy: .public)"
                    )
                    continue
                }

                guard sqlite3_column_type(genStmt, 2) == SQLITE_BLOB else {
                    continue
                }
                let actualLen = Int(sqlite3_column_bytes(genStmt, 2))
                guard actualLen > 0, actualLen <= Self.maxBlobSizeBytes else {
                    continue
                }
                if let ptr = sqlite3_column_blob(genStmt, 2) {
                    genMap[genIndex] = Data(bytes: ptr, count: actualLen)
                }
            }

            start = end
        }

        return .found(genMap: genMap, seenIndices: seenIndices)
    }

    private enum TableColumnsOutcome: Sendable {
        case columns(Set<String>)
        case busy
        case error(String)
    }

    private static func inspectTableColumns(
        _ handle: OpaquePointer,
        tableName: String
    ) -> TableColumnsOutcome {
        var stmt: OpaquePointer?
        defer {
            if let stmt {
                _ = sqlite3_finalize(stmt)
            }
        }
        let sql = "PRAGMA main.table_info('\(tableName)')"
        let prep = sqlite3_prepare_v2(handle, sql, -1, &stmt, nil)
        guard prep == SQLITE_OK, let active = stmt else {
            if Self.isBusyOrLocked(prep) {
                return .busy
            }
            return .error(Self.sqliteErrorString(handle, code: prep))
        }

        var columns: Set<String> = []
        while true {
            let rc = sqlite3_step(active)
            if rc == SQLITE_DONE {
                return .columns(columns)
            }
            if rc != SQLITE_ROW {
                if Self.isBusyOrLocked(rc) {
                    return .busy
                }
                return .error(Self.sqliteErrorString(handle, code: rc))
            }
            if sqlite3_column_type(active, 1) == SQLITE_TEXT,
               let textPtr = sqlite3_column_text(active, 1) {
                columns.insert(String(cString: textPtr).lowercased())
            }
        }
    }

    private struct DecodedStepMetadataBatch {
        let decodedSteps: [(stepIndex: Int, meta: AntigravityStepMetadataPayload)]
        let neededGenIndices: Set<Int>
        let decodeFailures: Int
    }

    private static func decodeStepMetadataBatch(
        _ rawSteps: [RawStepBlobRow],
        conversationID: String
    ) -> DecodedStepMetadataBatch {
        var decodedSteps: [(stepIndex: Int, meta: AntigravityStepMetadataPayload)] = []
        decodedSteps.reserveCapacity(rawSteps.count)
        var neededGenIndices: Set<Int> = []
        var decodeFailures = 0
        let sessionUUID = UUID(uuidString: conversationID)

        for row in rawSteps {
            let stepMeta: AntigravityStepMetadataPayload
            do {
                stepMeta = try ProtobufWireReader.parseStepMetadata(
                    from: row.metadataBlob,
                    maxBlobSize: Self.maxBlobSizeBytes
                )
            } catch {
                decodeFailures += 1
                Self.logger.warning(
                    "Failed decoding steps.metadata protobuf (\(conversationID, privacy: .private) step=\(row.stepIndex, privacy: .public)): \(String(describing: error), privacy: .public)"
                )
                continue
            }

            // Skip forked-session replayed steps whose origin UUID belongs to another conversation
            // (matches CC Switch native_models.rs fork deduplication).
            if let sourceSession = stepMeta.sourceSession,
               let originUUID = UUID(uuidString: sourceSession),
               originUUID != sessionUUID {
                continue
            }

            if let genIdx = stepMeta.generationIndex {
                neededGenIndices.insert(genIdx)
            }
            decodedSteps.append((stepIndex: row.stepIndex, meta: stepMeta))
        }

        return DecodedStepMetadataBatch(
            decodedSteps: decodedSteps,
            neededGenIndices: neededGenIndices,
            decodeFailures: decodeFailures
        )
    }

    private static func buildTurns(
        from decodedSteps: [(stepIndex: Int, meta: AntigravityStepMetadataPayload)],
        genMetadata: [Int: Data],
        conversationID: String,
        clientSurface: UsageClientSurface
    ) -> (turns: [RawUsageTurn], genDecodeFailures: Int) {
        var turns: [RawUsageTurn] = []
        turns.reserveCapacity(decodedSteps.count)
        var decodedGenCache: [Int: AntigravityGenMetadataPayload?] = [:]
        var genDecodeFailures = 0

        for entry in decodedSteps {
            let stepMeta = entry.meta
            var decodedGenMeta: AntigravityGenMetadataPayload?
            if let generationIndex = stepMeta.generationIndex {
                if let cached = decodedGenCache[generationIndex] {
                    decodedGenMeta = cached
                } else if let genBlob = genMetadata[generationIndex] {
                    do {
                        let parsed = try ProtobufWireReader.parseGenMetadata(
                            from: genBlob,
                            maxBlobSize: Self.maxBlobSizeBytes
                        )
                        decodedGenCache[generationIndex] = parsed
                        decodedGenMeta = parsed
                    } catch {
                        genDecodeFailures += 1
                        decodedGenCache[generationIndex] = nil
                        Self.logger.warning(
                            "Failed decoding gen_metadata.data protobuf (\(conversationID, privacy: .private) gen=\(generationIndex, privacy: .public)): \(String(describing: error), privacy: .public)"
                        )
                    }
                }
            }

            // Prefer step-level usage counters (steps.metadata tag 9) over generation-level usage
            // (gen_metadata.data tag 4) because a generation record can aggregate multiple steps.
            let inputTokens: Int64
            let effectiveOutput: Int64
            let thinkingTokens: Int64?
            let cacheReadTokens: Int64
            let cacheWriteTokens: Int64
            let hasExplicitCacheFields: Bool

            if let stepUsage = stepMeta.stepUsage {
                inputTokens = stepUsage.inputTokens
                effectiveOutput = stepUsage.effectiveOutputTokens
                thinkingTokens = stepUsage.thinkingTokens
                cacheReadTokens = stepUsage.cacheReadTokens
                cacheWriteTokens = stepUsage.cacheWriteTokens
                hasExplicitCacheFields = stepUsage.hasExplicitCacheFields
            } else if let genMeta = decodedGenMeta, genMeta.hasUsageField {
                inputTokens = genMeta.inputTokens
                if genMeta.outputTokens > 0 {
                    effectiveOutput = genMeta.outputTokens
                } else {
                    effectiveOutput = (genMeta.thinkingTokens ?? 0) + (genMeta.responseOutputTokens ?? 0)
                }
                thinkingTokens = genMeta.thinkingTokens
                cacheReadTokens = genMeta.cacheReadTokens
                cacheWriteTokens = genMeta.cacheWriteTokens
                hasExplicitCacheFields = genMeta.hasExplicitCacheFields
            } else {
                continue
            }

            let canonicalModel = Self.trimmedNonEmpty(decodedGenMeta?.canonicalModel)
            let displayLabel = Self.trimmedNonEmpty(decodedGenMeta?.displayLabel)
            let rawModelID = canonicalModel ?? displayLabel ?? "unknown"
            let hasNativeTiming = (decodedGenMeta?.ttftMs != nil || decodedGenMeta?.streamingMs != nil)

            let turn = RawUsageTurn(
                conversationID: conversationID,
                stepIndex: entry.stepIndex,
                timestamp: stepMeta.timestamp,
                rawModelID: rawModelID,
                displayLabel: displayLabel,
                inputTokens: inputTokens,
                outputTokens: effectiveOutput,
                thinkingTokens: thinkingTokens,
                cacheReadTokens: cacheReadTokens,
                cacheWriteTokens: cacheWriteTokens,
                cacheWrite1hTokens: 0,
                ttftMs: decodedGenMeta?.ttftMs,
                streamingMs: decodedGenMeta?.streamingMs,
                hasNativeTiming: hasNativeTiming,
                hasExplicitCacheFields: hasExplicitCacheFields,
                source: .sqliteProtobuf,
                responseID: decodedGenMeta?.responseId,
                generationIndex: stepMeta.generationIndex,
                clientSurface: clientSurface
            )

            guard !turn.isEmptyUsage else {
                continue
            }
            turns.append(turn)
        }

        turns.sort { $0.stepIndex < $1.stepIndex }
        return (turns: turns, genDecodeFailures: genDecodeFailures)
    }

    private static func decodeSQLiteSnapshot(
        _ snapshot: RawSQLiteSnapshot,
        conversationID: String,
        clientSurface: UsageClientSurface
    ) -> (turns: [RawUsageTurn], protobufDecodeFailures: Int) {
        let batch = decodeStepMetadataBatch(snapshot.steps, conversationID: conversationID)
        let built = buildTurns(
            from: batch.decodedSteps,
            genMetadata: snapshot.genMetadata,
            conversationID: conversationID,
            clientSurface: clientSurface
        )
        return (
            turns: built.turns,
            protobufDecodeFailures: batch.decodeFailures + built.genDecodeFailures
        )
    }

    private static func isBusyOrLocked(_ code: Int32) -> Bool {
        let primary = code & 0xFF
        return primary == SQLITE_BUSY || primary == SQLITE_LOCKED
    }

    private static func sqliteErrorString(_ handle: OpaquePointer, code: Int32) -> String {
        if let msg = sqlite3_errmsg(handle) {
            return "SQLite(\(code)): \(String(cString: msg))"
        }
        return "SQLite(\(code))"
    }

    // MARK: - Path C: Read-Only Conversation Summaries Metadata (`conversation_summaries.db`)

    private enum SummaryCopyOutOutcome: Sendable {
        case rows([UsageCachedSummaryRow])
        case foreign
        case busy
        case error(String)
    }

    private enum SummaryReadOutcome: Sendable {
        case success(rows: [UsageCachedSummaryRow], fingerprint: UsageDatabaseFingerprint)
        case foreign(fingerprint: UsageDatabaseFingerprint)
        case busy
        case disappeared
        case unreadable(String)
    }

    private static func readConversationSummariesWithRetry(
        at dbURL: URL,
        scanRootSurface: UsageClientSurface,
        preflight: DatabasePreflight
    ) async throws -> SummaryReadOutcome {
        var currentPreflight = preflight
        for attempt in 0...Self.busyRetryBaseDelaysMs.count {
            try Task.checkCancellation()
            let outcome = readConversationSummaries(
                at: dbURL,
                scanRootSurface: scanRootSurface,
                preflight: currentPreflight
            )
            guard case .busy = outcome else {
                return outcome
            }
            if attempt < Self.busyRetryBaseDelaysMs.count {
                let baseMs = Self.busyRetryBaseDelaysMs[attempt]
                let jitterMs = UInt64.random(in: 0...10)
                try await Task.sleep(nanoseconds: (baseMs + jitterMs) * 1_000_000)
                try Task.checkCancellation()
                switch preflightDatabase(at: dbURL) {
                case .ready(let refreshed):
                    currentPreflight = refreshed
                case .oversized(_, _, _, let combinedSize):
                    return .unreadable("conversation_summaries.db exceeded size budget during retry (\(combinedSize) bytes)")
                case .ignored:
                    return .disappeared
                }
            }
        }
        return .busy
    }

    private static func readConversationSummaries(
        at dbURL: URL,
        scanRootSurface: UsageClientSurface,
        preflight: DatabasePreflight
    ) -> SummaryReadOutcome {
        if preflight.isIdleWithoutSidecars {
            let before = IdleVerificationSnapshot(
                dbInode: preflight.dbStat.inode,
                dbMtimeNs: preflight.dbStat.mtimeNs,
                dbSize: preflight.dbStat.size,
                walExists: false,
                shmExists: false
            )
            let immutableOutcome = copyOutConversationSummaries(
                at: dbURL,
                scanRootSurface: scanRootSurface,
                immutable: true
            )
            let after = Self.captureIdleVerification(at: dbURL)

            if after == before {
                switch immutableOutcome {
                case .rows(let rows):
                    return .success(rows: rows, fingerprint: preflight.fingerprint)
                case .foreign:
                    return .foreign(fingerprint: preflight.fingerprint)
                case .busy:
                    return .busy
                case .error(let detail):
                    return .unreadable(detail)
                }
            }

            Self.logger.info(
                "Idle conversation_summaries.db changed during immutable read; retrying via normal read-only mode"
            )
            switch Self.preflightDatabase(at: dbURL) {
            case .ready(let refreshedPreflight):
                return readConversationSummariesNormalReadOnly(
                    at: dbURL,
                    scanRootSurface: scanRootSurface,
                    fingerprint: refreshedPreflight.fingerprint
                )
            case .oversized(_, _, _, let combinedSize):
                return .unreadable("conversation_summaries.db exceeded size budget during retry (\(combinedSize) bytes)")
            case .ignored:
                return .disappeared
            }
        }

        return readConversationSummariesNormalReadOnly(
            at: dbURL,
            scanRootSurface: scanRootSurface,
            fingerprint: preflight.fingerprint
        )
    }

    private static func readConversationSummariesNormalReadOnly(
        at dbURL: URL,
        scanRootSurface: UsageClientSurface,
        fingerprint: UsageDatabaseFingerprint
    ) -> SummaryReadOutcome {
        switch copyOutConversationSummaries(at: dbURL, scanRootSurface: scanRootSurface, immutable: false) {
        case .rows(let rows):
            return .success(rows: rows, fingerprint: fingerprint)
        case .foreign:
            return .foreign(fingerprint: fingerprint)
        case .busy:
            return .busy
        case .error(let detail):
            return .unreadable(detail)
        }
    }

    private static func copyOutConversationSummaries(
        at dbURL: URL,
        scanRootSurface: UsageClientSurface,
        immutable: Bool
    ) -> SummaryCopyOutOutcome {
        var db: OpaquePointer?
        let openStatus: Int32
        if immutable {
            let uri = Self.makeImmutableReadOnlyURI(forPath: dbURL.path)
            openStatus = sqlite3_open_v2(
                uri,
                &db,
                SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOMUTEX,
                nil
            )
        } else {
            openStatus = sqlite3_open_v2(
                dbURL.path,
                &db,
                SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX,
                nil
            )
        }

        guard openStatus == SQLITE_OK, let handle = db else {
            let detail = db.flatMap { sqlite3_errmsg($0) }.map { String(cString: $0) } ?? "sqlite_open_v2(\(openStatus))"
            if let db {
                _ = sqlite3_close_v2(db)
            }
            if Self.isBusyOrLocked(openStatus) {
                return .busy
            }
            return .error(detail)
        }

        defer {
            _ = sqlite3_close_v2(handle)
        }

        if !immutable {
            _ = sqlite3_busy_timeout(handle, Self.sqliteBusyTimeoutMs)
        }

        let sqlLengthLimit = Int32(min(Self.maxBlobSizeBytes + 4096, Int(Int32.max)))
        _ = sqlite3_limit(handle, SQLITE_LIMIT_LENGTH, sqlLengthLimit)

        let beginStatus = sqlite3_exec(handle, "BEGIN DEFERRED", nil, nil, nil)
        guard beginStatus == SQLITE_OK else {
            if Self.isBusyOrLocked(beginStatus) {
                return .busy
            }
            return .error(Self.sqliteErrorString(handle, code: beginStatus))
        }
        defer {
            _ = sqlite3_exec(handle, "ROLLBACK", nil, nil, nil)
        }

        let schemaOutcome = Self.inspectTableColumns(handle, tableName: "conversation_summaries")
        let columns: Set<String>
        switch schemaOutcome {
        case .columns(let cols):
            columns = cols
        case .busy:
            return .busy
        case .error(let msg):
            return .error(msg)
        }

        guard columns.contains("conversation_id") else {
            return .foreign
        }

        let titleExpr = columns.contains("title") ? "title" : "NULL"
        let workspaceExpr = columns.contains("workspace_uris") ? "workspace_uris" : "NULL"
        let parentExpr = columns.contains("parent_conversation_id") ? "parent_conversation_id" : "NULL"
        let depthExpr = columns.contains("nesting_depth") ? "nesting_depth" : "0"
        let agentExpr = columns.contains("agent_name") ? "agent_name" : "NULL"
        let modifiedExpr = columns.contains("last_modified_time") ? "CAST(last_modified_time AS TEXT)" : "NULL"
        let appDataDirExpr = columns.contains("app_data_dir") ? "app_data_dir" : "NULL"

        // Explicitly select only populated semantic columns (ignoring empty `source`, `group_id`, `battle_id`).
        let sql = """
        SELECT conversation_id, \(titleExpr), \(workspaceExpr), \(parentExpr), \(depthExpr), \(agentExpr), \(modifiedExpr), \(appDataDirExpr)
        FROM main.conversation_summaries
        WHERE conversation_id IS NOT NULL
        """

        var stmt: OpaquePointer?
        defer {
            if let stmt {
                _ = sqlite3_finalize(stmt)
            }
        }
        let prepStatus = sqlite3_prepare_v2(handle, sql, -1, &stmt, nil)
        guard prepStatus == SQLITE_OK, let active = stmt else {
            if Self.isBusyOrLocked(prepStatus) {
                return .busy
            }
            return .error(Self.sqliteErrorString(handle, code: prepStatus))
        }

        var rows: [UsageCachedSummaryRow] = []
        while true {
            let rc = sqlite3_step(active)
            if rc == SQLITE_DONE {
                break
            }
            if rc != SQLITE_ROW {
                if Self.isBusyOrLocked(rc) {
                    return .busy
                }
                return .error(Self.sqliteErrorString(handle, code: rc))
            }

            guard let convID = Self.readSQLiteTextColumn(active, index: 0) else {
                continue
            }
            let title = Self.readSQLiteTextColumn(active, index: 1)
            let workspaceURIsRaw = Self.readSQLiteTextColumn(active, index: 2)
            let workspaceURI = Self.parsePreferredWorkspaceURI(from: workspaceURIsRaw)
            let parentID = Self.readSQLiteTextColumn(active, index: 3)
            let nestingDepth: Int = {
                switch sqlite3_column_type(active, 4) {
                case SQLITE_INTEGER:
                    return min(64, max(0, Int(clamping: sqlite3_column_int64(active, 4))))
                case SQLITE_TEXT:
                    if let txt = Self.readSQLiteTextColumn(active, index: 4), let parsed = Int(txt) {
                        return min(64, max(0, parsed))
                    }
                    return 0
                default:
                    return 0
                }
            }()
            let agentName = Self.readSQLiteTextColumn(active, index: 5)
            let lastModifiedTime = Self.readSQLiteTextColumn(active, index: 6)
            let appDataDir = Self.readSQLiteTextColumn(active, index: 7)

            let metadata = UsageConversationMetadata(
                conversationID: convID,
                title: title,
                workspaceURI: workspaceURI,
                parentConversationID: parentID,
                nestingDepth: nestingDepth,
                agentName: agentName,
                clientSurface: scanRootSurface
            )
            rows.append(
                UsageCachedSummaryRow(
                    metadata: metadata,
                    scanRootSurface: scanRootSurface,
                    appDataDir: appDataDir,
                    lastModifiedTime: lastModifiedTime
                )
            )
        }

        rows.sort { $0.metadata.conversationID < $1.metadata.conversationID }
        return .rows(rows)
    }

    private static func readSQLiteTextColumn(_ stmt: OpaquePointer, index: Int32) -> String? {
        let colType = sqlite3_column_type(stmt, index)
        guard colType != SQLITE_NULL else { return nil }
        guard let ptr = sqlite3_column_text(stmt, index) else { return nil }
        let byteLen = Int(sqlite3_column_bytes(stmt, index))
        guard byteLen > 0, byteLen <= maxBlobSizeBytes else { return nil }
        return trimmedNonEmpty(String(cString: ptr))
    }

    internal static func parsePreferredWorkspaceURI(from raw: String?) -> String? {
        guard let trimmed = trimmedNonEmpty(raw) else { return nil }
        if trimmed.hasPrefix("[") {
            guard let data = trimmed.data(using: .utf8),
                  let jsonArray = try? JSONSerialization.jsonObject(with: data) as? [Any] else {
                return nil
            }
            var firstValid: String?
            for item in jsonArray {
                guard let candidate = item as? String,
                      let clean = trimmedNonEmpty(candidate) else { continue }
                let lower = clean.lowercased()
                guard lower.hasPrefix("file://") || clean.hasPrefix("/") else { continue }
                if firstValid == nil {
                    firstValid = clean
                }
                if let normalized = UsageAggregator.normalizeWorkspaceURI(clean),
                   !normalized.isTemporaryWorktree {
                    return clean
                }
            }
            return firstValid
        }
        let lower = trimmed.lowercased()
        guard lower.hasPrefix("file://") || trimmed.hasPrefix("/") else {
            return nil
        }
        return trimmed
    }

    /// Deduplicates conversation summary rows across scan roots (e.g., `antigravity` and `antigravity-cli`),
    /// preferring rows matching the turn's actual source root and richer metadata (non-empty title,
    /// parent, non-worktree workspace, agent name), while merging missing fields cleanly.
    private static func deduplicateConversationSummaries(
        _ rows: [UsageCachedSummaryRow],
        turns: [RawUsageTurn]
    ) -> [String: UsageConversationMetadata] {
        guard !rows.isEmpty else { return [:] }

        var turnSurfaceVotes: [String: [UsageClientSurface: Int]] = [:]
        for turn in turns {
            if let surface = turn.clientSurface, surface != .unknown {
                turnSurfaceVotes[turn.conversationID, default: [:]][surface, default: 0] += 1
            }
        }
        var turnSurfaceByConvID: [String: UsageClientSurface] = [:]
        turnSurfaceByConvID.reserveCapacity(turnSurfaceVotes.count)
        for (convID, votes) in turnSurfaceVotes {
            if let best = votes.min(by: { lhs, rhs in
                if lhs.value != rhs.value { return lhs.value > rhs.value }
                return lhs.key.rawValue < rhs.key.rawValue
            })?.key {
                turnSurfaceByConvID[convID] = best
            }
        }

        var grouped: [String: [UsageCachedSummaryRow]] = [:]
        grouped.reserveCapacity(rows.count)
        for row in rows {
            grouped[row.metadata.conversationID, default: []].append(row)
        }

        var result: [String: UsageConversationMetadata] = [:]
        result.reserveCapacity(grouped.count)

        for (convID, candidates) in grouped {
            let turnSurface = turnSurfaceByConvID[convID]
            let ranked = candidates.sorted { lhs, rhs in
                shouldPreferSummaryRow(lhs, over: rhs, turnSurface: turnSurface)
            }
            guard let winner = ranked.first else { continue }

            var title = winner.metadata.title
            var workspaceURI = winner.metadata.workspaceURI
            var workspaceIsWorktree = workspaceURI.flatMap { UsageAggregator.normalizeWorkspaceURI($0)?.isTemporaryWorktree } ?? false
            var parentID = winner.metadata.parentConversationID
            var nestingDepth = winner.metadata.nestingDepth
            var agentName = winner.metadata.agentName

            for other in ranked.dropFirst() {
                if title == nil, let candidateTitle = other.metadata.title {
                    title = candidateTitle
                }
                if let candidateWS = other.metadata.workspaceURI {
                    let candWorktree = UsageAggregator.normalizeWorkspaceURI(candidateWS)?.isTemporaryWorktree ?? false
                    if workspaceURI == nil || (workspaceIsWorktree && !candWorktree) {
                        workspaceURI = candidateWS
                        workspaceIsWorktree = candWorktree
                    }
                }
                if parentID == nil, let candidateParent = other.metadata.parentConversationID {
                    parentID = candidateParent
                    if nestingDepth == 0 {
                        nestingDepth = other.metadata.nestingDepth
                    }
                }
                if agentName == nil, let candidateAgent = other.metadata.agentName {
                    agentName = candidateAgent
                }
                if nestingDepth == 0 && other.metadata.nestingDepth > 0 {
                    nestingDepth = other.metadata.nestingDepth
                }
            }

            let appDataDirSurface = UsageClientSurface.fromRootName(winner.appDataDir)
            let resolvedSurface: UsageClientSurface
            if let turnSurface, turnSurface != .unknown {
                resolvedSurface = turnSurface
            } else if appDataDirSurface != .unknown {
                resolvedSurface = appDataDirSurface
            } else {
                resolvedSurface = winner.scanRootSurface
            }

            result[convID] = UsageConversationMetadata(
                conversationID: convID,
                title: title,
                workspaceURI: workspaceURI,
                parentConversationID: parentID,
                nestingDepth: nestingDepth,
                agentName: agentName,
                clientSurface: resolvedSurface
            )
        }

        return result
    }

    private static func summaryRowRichnessScore(_ row: UsageCachedSummaryRow) -> Int {
        var score = 0
        if row.metadata.title != nil { score += 2 }
        if row.metadata.parentConversationID != nil { score += 2 }
        if let ws = row.metadata.workspaceURI {
            let isWorktree = UsageAggregator.normalizeWorkspaceURI(ws)?.isTemporaryWorktree ?? false
            score += isWorktree ? 1 : 2
        }
        if row.metadata.agentName != nil { score += 1 }
        return score
    }

    private static func shouldPreferSummaryRow(
        _ lhs: UsageCachedSummaryRow,
        over rhs: UsageCachedSummaryRow,
        turnSurface: UsageClientSurface?
    ) -> Bool {
        if let turnSurface, turnSurface != .unknown {
            let lhsMatchesTurnRoot = (lhs.scanRootSurface == turnSurface)
            let rhsMatchesTurnRoot = (rhs.scanRootSurface == turnSurface)
            if lhsMatchesTurnRoot != rhsMatchesTurnRoot {
                return lhsMatchesTurnRoot
            }
        }

        let lhsRichness = summaryRowRichnessScore(lhs)
        let rhsRichness = summaryRowRichnessScore(rhs)
        if lhsRichness != rhsRichness {
            return lhsRichness > rhsRichness
        }

        let lhsNative = (UsageClientSurface.fromRootName(lhs.appDataDir) == lhs.scanRootSurface)
        let rhsNative = (UsageClientSurface.fromRootName(rhs.appDataDir) == rhs.scanRootSurface)
        if lhsNative != rhsNative {
            return lhsNative
        }

        switch (lhs.lastModifiedTime, rhs.lastModifiedTime) {
        case (.some(let l), .some(let r)) where l != r:
            return l > r
        case (.some, .none):
            return true
        case (.none, .some):
            return false
        default:
            break
        }

        return lhs.scanRootSurface.rawValue < rhs.scanRootSurface.rawValue
    }

    // MARK: - Path B: JSONL 64 KiB Append-Only Streaming Pre-Filter

    private struct TranscriptIncrementalContext: Sendable {
        let cachedTurns: [RawUsageTurn]
        let expectedInode: UInt64
        let startOffset: Int64
        let initialInheritedModel: String?
        let previousPrunedByDBConvID: String?
    }

    private enum TranscriptReadOutcome: Sendable {
        case success(
            turns: [RawUsageTurn],
            fingerprint: UsageTranscriptFingerprint,
            parsedByteOffset: Int64,
            lastInheritedModel: String?,
            usedIncremental: Bool
        )
        case skipped(String)
    }

    private static func readTranscriptTurnsStreaming(
        at url: URL,
        conversationID: String,
        clientSurface: UsageClientSurface,
        incremental: TranscriptIncrementalContext?
    ) -> TranscriptReadOutcome {
        do {
            try AtomicFileStore.rejectIfSymlink(at: url)
        } catch {
            return .skipped(error.localizedDescription)
        }

        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else {
            let err = errno
            if err == ELOOP {
                return .skipped("Refused symlink (ELOOP)")
            }
            return .skipped("open failed (errno=\(err))")
        }
        defer { _ = close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0 else {
            return .skipped("fstat failed (errno=\(errno))")
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            return .skipped("Refused non-regular file")
        }
        let statSnap = Self.makeStatSnapshot(st)
        guard statSnap.size <= Self.maxTranscriptBudgetBytes else {
            return .skipped("Transcript exceeds 256 MiB budget (\(statSnap.size) bytes)")
        }

        let fingerprint = UsageTranscriptFingerprint(
            inode: statSnap.inode,
            mtimeNs: statSnap.mtimeNs,
            size: statSnap.size
        )

        var usedIncremental = false
        var effectiveStartOffset: Int64 = 0
        var effectiveInitialModel: String?
        var cachedTurnsForMerge: [RawUsageTurn] = []

        if let inc = incremental,
           inc.startOffset > 0,
           statSnap.inode == inc.expectedInode,
           statSnap.size >= inc.startOffset {
            let seeked = lseek(fd, off_t(inc.startOffset), SEEK_SET)
            if seeked == off_t(inc.startOffset) {
                usedIncremental = true
                effectiveStartOffset = inc.startOffset
                effectiveInitialModel = inc.initialInheritedModel
                cachedTurnsForMerge = inc.cachedTurns
            } else {
                _ = lseek(fd, 0, SEEK_SET)
            }
        }

        var chunk = [UInt8](repeating: 0, count: Self.streamingChunkSize)
        var lineBuffer: [UInt8] = []
        lineBuffer.reserveCapacity(8 * 1024)
        var discardingOversizedLine = false
        var turnsByStepIndex: [Int: RawUsageTurn] = [:]
        var allSettingsModelsByStep: [(stepIndex: Int, model: String)] = []
        var committedSettingsModelsByStep: [(stepIndex: Int, model: String)] = []
        let decoder = JSONDecoder()

        func flushLine(isCommittedNewline: Bool) {
            defer {
                lineBuffer.removeAll(keepingCapacity: true)
                discardingOversizedLine = false
            }
            guard !discardingOversizedLine, !lineBuffer.isEmpty else {
                return
            }
            if lineBuffer.last == 0x0D {
                lineBuffer.removeLast()
            }
            guard !lineBuffer.isEmpty else {
                return
            }

            // Fast UTF-8 byte pre-filter BEFORE invoking JSONDecoder:
            // match either completed PLANNER_RESPONSE rows or USER_INPUT Model Selection switches.
            let isPlannerDone = Self.containsByteSubsequence(lineBuffer, needle: Self.plannerResponseBytes)
                && Self.containsByteSubsequence(lineBuffer, needle: Self.doneBytes)
            let isModelSwitch = !isPlannerDone
                && Self.containsByteSubsequence(lineBuffer, needle: Self.userInputBytes)
                && Self.containsByteSubsequence(lineBuffer, needle: Self.modelSelectionBytes)
            guard isPlannerDone || isModelSwitch else {
                return
            }

            let lineData = Data(lineBuffer)
            let dto: TranscriptLineDTO
            do {
                dto = try decoder.decode(TranscriptLineDTO.self, from: lineData)
            } catch {
                if isCommittedNewline {
                    Self.logger.warning(
                        "Failed decoding matched JSONL line (\(conversationID, privacy: .private)): \(error.localizedDescription, privacy: .private)"
                    )
                } else {
                    Self.logger.debug(
                        "Deferred incomplete trailing JSONL line (\(conversationID, privacy: .private))"
                    )
                }
                return
            }

            guard let stepIndex = dto.stepIndex, stepIndex >= 0 else {
                return
            }

            if dto.type == "USER_INPUT" {
                if let content = dto.content,
                   let selectedModel = Self.extractModelFromSettingsChange(content) {
                    allSettingsModelsByStep.append((stepIndex: stepIndex, model: selectedModel))
                    if isCommittedNewline {
                        committedSettingsModelsByStep.append((stepIndex: stepIndex, model: selectedModel))
                    }
                }
                return
            }

            guard dto.type == "PLANNER_RESPONSE", dto.status == "DONE" else {
                return
            }

            let rawModelID = Self.trimmedNonEmpty(dto.model) ?? "unknown"
            let cacheWrite5m = dto.cacheWriteTokens ?? dto.cacheCreationTokens ?? 0
            let turn = RawUsageTurn(
                conversationID: conversationID,
                stepIndex: stepIndex,
                timestamp: dto.parsedTimestamp,
                rawModelID: rawModelID,
                displayLabel: nil,
                inputTokens: dto.inputTokens ?? 0,
                outputTokens: dto.outputTokens ?? 0,
                thinkingTokens: dto.thinkingTokens,
                cacheReadTokens: dto.cacheReadTokens ?? 0,
                cacheWriteTokens: cacheWrite5m,
                cacheWrite1hTokens: dto.cacheWrite1hTokens ?? 0,
                ttftMs: nil,
                streamingMs: nil,
                hasNativeTiming: false,
                hasExplicitCacheFields: dto.hasExplicitCacheFields,
                source: .transcriptJSONL,
                responseID: nil,
                clientSurface: clientSurface
            )
            guard !turn.isEmptyUsage else {
                return
            }
            // Latest exported line for a step wins (matches CC Switch spanned_records).
            turnsByStepIndex[stepIndex] = turn
        }

        var currentOffset: Int64 = effectiveStartOffset
        var lastNewlineEndOffset: Int64 = effectiveStartOffset

        while true {
            let bytesRead = read(fd, &chunk, chunk.count)
            if bytesRead < 0 {
                if errno == EINTR {
                    continue
                }
                return .skipped("read failed (errno=\(errno))")
            }
            if bytesRead == 0 {
                break
            }

            var sliceStart = 0
            for idx in 0..<bytesRead {
                if chunk[idx] == 0x0A { // '\n'
                    if !discardingOversizedLine && idx > sliceStart {
                        let segmentLen = idx - sliceStart
                        if lineBuffer.count + segmentLen <= Self.maxJSONLLineBytes {
                            lineBuffer.append(contentsOf: chunk[sliceStart..<idx])
                        } else {
                            discardingOversizedLine = true
                            lineBuffer.removeAll(keepingCapacity: false)
                        }
                    }
                    flushLine(isCommittedNewline: true)
                    lastNewlineEndOffset = currentOffset + Int64(idx + 1)
                    sliceStart = idx + 1
                }
            }

            if sliceStart < bytesRead && !discardingOversizedLine {
                let segmentLen = bytesRead - sliceStart
                if lineBuffer.count + segmentLen <= Self.maxJSONLLineBytes {
                    lineBuffer.append(contentsOf: chunk[sliceStart..<bytesRead])
                } else {
                    discardingOversizedLine = true
                    lineBuffer.removeAll(keepingCapacity: false)
                }
            }

            currentOffset += Int64(bytesRead)
        }

        // Decode a complete trailing JSON line without '\n' for this pass WITHOUT advancing
        // `lastNewlineEndOffset`, so future appends never split lines and deduplication stays exact.
        if !lineBuffer.isEmpty {
            flushLine(isCommittedNewline: false)
        }

        // Persist `lastInheritedModel` strictly up to `lastNewlineEndOffset` so future incremental
        // passes starting at `lastNewlineEndOffset` see exact model selection state.
        let newLastInheritedModel: String?
        if !committedSettingsModelsByStep.isEmpty {
            committedSettingsModelsByStep.sort { $0.stepIndex < $1.stepIndex }
            newLastInheritedModel = committedSettingsModelsByStep.last?.model
        } else {
            newLastInheritedModel = effectiveInitialModel
        }

        // Inherit active `Model Selection` from prior USER_INPUT steps (including cached cross-increment model)
        // when a response omits `model`.
        let sortedSteps = turnsByStepIndex.keys.sorted()
        var deltaTurns: [RawUsageTurn] = []
        deltaTurns.reserveCapacity(sortedSteps.count)
        if allSettingsModelsByStep.isEmpty && effectiveInitialModel == nil {
            for step in sortedSteps {
                if let turn = turnsByStepIndex[step] {
                    deltaTurns.append(turn)
                }
            }
        } else {
            allSettingsModelsByStep.sort { $0.stepIndex < $1.stepIndex }
            var switchIdx = 0
            var activeModel: String? = effectiveInitialModel
            for step in sortedSteps {
                while switchIdx < allSettingsModelsByStep.count && allSettingsModelsByStep[switchIdx].stepIndex <= step {
                    activeModel = allSettingsModelsByStep[switchIdx].model
                    switchIdx += 1
                }
                guard let turn = turnsByStepIndex[step] else { continue }
                if turn.rawModelID == "unknown", let inherited = activeModel {
                    deltaTurns.append(
                        RawUsageTurn(
                            conversationID: turn.conversationID,
                            stepIndex: turn.stepIndex,
                            timestamp: turn.timestamp,
                            rawModelID: inherited,
                            displayLabel: inherited,
                            inputTokens: turn.inputTokens,
                            outputTokens: turn.outputTokens,
                            thinkingTokens: turn.thinkingTokens,
                            cacheReadTokens: turn.cacheReadTokens,
                            cacheWriteTokens: turn.cacheWriteTokens,
                            cacheWrite1hTokens: turn.cacheWrite1hTokens,
                            ttftMs: turn.ttftMs,
                            streamingMs: turn.streamingMs,
                            hasNativeTiming: turn.hasNativeTiming,
                            hasExplicitCacheFields: turn.hasExplicitCacheFields,
                            source: turn.source,
                            responseID: turn.responseID,
                            generationIndex: turn.generationIndex,
                            clientSurface: turn.clientSurface
                        )
                    )
                } else {
                    deltaTurns.append(turn)
                }
            }
        }

        let finalTurns: [RawUsageTurn]
        if usedIncremental {
            var mergedByStep: [Int: RawUsageTurn] = [:]
            mergedByStep.reserveCapacity(cachedTurnsForMerge.count + deltaTurns.count)
            for turn in cachedTurnsForMerge {
                mergedByStep[turn.stepIndex] = turn
            }
            for turn in deltaTurns {
                mergedByStep[turn.stepIndex] = turn
            }
            finalTurns = mergedByStep.keys.sorted().compactMap { mergedByStep[$0] }
        } else {
            finalTurns = deltaTurns
        }

        return .success(
            turns: finalTurns,
            fingerprint: fingerprint,
            parsedByteOffset: lastNewlineEndOffset,
            lastInheritedModel: newLastInheritedModel,
            usedIncremental: usedIncremental
        )
    }

    /// Parses `changed setting \`Model Selection\` from X to Y` from `USER_INPUT` content
    /// (matches CC Switch `session_manager/providers/agy.rs::model_from_settings_change`).
    internal static func extractModelFromSettingsChange(_ content: String) -> String? {
        guard let markerRange = content.range(of: "Model Selection") else {
            return nil
        }
        let rest = content[markerRange.lowerBound...]
        guard let toRange = rest.range(of: " to ") else {
            return nil
        }
        let tail = rest[toRange.upperBound...]
        let endIdx = [
            tail.range(of: ". ")?.lowerBound,
            tail.firstIndex(of: "\n"),
            tail.firstIndex(of: "`")
        ]
        .compactMap { $0 }
        .min() ?? tail.endIndex
        let candidate = tail[..<endIdx]
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candidate.isEmpty, candidate.lowercased() != "none" else {
            return nil
        }
        return candidate
    }

    private static func containsByteSubsequence(_ haystack: [UInt8], needle: [UInt8]) -> Bool {
        let needleCount = needle.count
        guard needleCount > 0, haystack.count >= needleCount else {
            return false
        }
        let firstByte = needle[0]
        let lastStart = haystack.count - needleCount
        var i = 0
        while i <= lastStart {
            if haystack[i] == firstByte {
                var matched = true
                var j = 1
                while j < needleCount {
                    if haystack[i + j] != needle[j] {
                        matched = false
                        break
                    }
                    j += 1
                }
                if matched {
                    return true
                }
            }
            i += 1
        }
        return false
    }

    private struct TranscriptLineDTO: Decodable {
        let type: String?
        let status: String?
        let stepIndex: Int?
        let parsedTimestamp: Date?
        let model: String?
        let content: String?
        let inputTokens: Int64?
        let outputTokens: Int64?
        let cacheReadTokens: Int64?
        let cacheWriteTokens: Int64?
        let cacheCreationTokens: Int64?
        let cacheWrite1hTokens: Int64?
        let thinkingTokens: Int64?
        let hasExplicitCacheFields: Bool

        private enum CodingKeys: String, CodingKey {
            case type
            case status
            case stepIndex = "step_index"
            case createdAt = "created_at"
            case model
            case content
            case inputTokens = "input_tokens"
            case outputTokens = "output_tokens"
            case cacheReadTokens = "cache_read_tokens"
            case cacheWriteTokens = "cache_write_tokens"
            case cacheCreationTokens = "cache_creation_tokens"
            case cacheWrite1hTokens = "cache_write_1h_tokens"
            case thinkingTokens = "thinking_tokens"
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.type = try container.decodeIfPresent(String.self, forKey: .type)
            self.status = try container.decodeIfPresent(String.self, forKey: .status)
            self.stepIndex = try container.decodeIfPresent(Int.self, forKey: .stepIndex)
            self.model = try container.decodeIfPresent(String.self, forKey: .model)
            self.content = try container.decodeIfPresent(String.self, forKey: .content)
            self.inputTokens = try container.decodeIfPresent(Int64.self, forKey: .inputTokens)
            self.outputTokens = try container.decodeIfPresent(Int64.self, forKey: .outputTokens)
            self.cacheReadTokens = try container.decodeIfPresent(Int64.self, forKey: .cacheReadTokens)
            self.cacheWriteTokens = try container.decodeIfPresent(Int64.self, forKey: .cacheWriteTokens)
            self.cacheCreationTokens = try container.decodeIfPresent(Int64.self, forKey: .cacheCreationTokens)
            self.cacheWrite1hTokens = try container.decodeIfPresent(Int64.self, forKey: .cacheWrite1hTokens)
            self.thinkingTokens = try container.decodeIfPresent(Int64.self, forKey: .thinkingTokens)

            self.hasExplicitCacheFields = (self.cacheReadTokens != nil)
                || (self.cacheWriteTokens != nil)
                || (self.cacheCreationTokens != nil)
                || (self.cacheWrite1hTokens != nil)

            if let createdStr = try? container.decodeIfPresent(String.self, forKey: .createdAt) {
                self.parsedTimestamp = AntigravityUsageCollector.parseISO8601Date(createdStr)
            } else if let epochNum = try? container.decodeIfPresent(Double.self, forKey: .createdAt) {
                // Treat values > 1e12 as milliseconds since 1970, otherwise seconds.
                let seconds = epochNum > 1_000_000_000_000 ? (epochNum / 1_000.0) : epochNum
                self.parsedTimestamp = Date(timeIntervalSince1970: seconds)
            } else {
                self.parsedTimestamp = nil
            }
        }
    }

    private static func parseISO8601Date(_ raw: String) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let parsed = try? iso8601FractionalStyle.parse(trimmed) {
            return parsed
        }
        if let parsed = try? iso8601WholeStyle.parse(trimmed) {
            return parsed
        }
        return nil
    }

    private static func trimmedNonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    // MARK: - Incremental Price-Free SQLite WAL Disk Cache (`usage-cache.sqlite`)

    private func loadCacheIfNeeded() throws -> UsageCacheSnapshot {
        if let cached = inMemoryCache {
            return cached
        }
        guard let cacheURL = cacheFileURL else {
            let empty = UsageCacheSnapshot.empty(schemaVersion: Self.cacheSchemaVersion)
            inMemoryCache = empty
            return empty
        }
        let store: UsageSQLiteCacheStore
        if let existing = cacheStore {
            store = existing
        } else {
            store = UsageSQLiteCacheStore(
                fileURL: cacheURL,
                expectedSchemaVersion: Self.cacheSchemaVersion
            )
            cacheStore = store
        }
        let snapshot = try store.loadSnapshot()
        inMemoryCache = snapshot
        return snapshot
    }
}

public import Foundation
public import HimalayaCore
internal import Darwin
internal import os
internal import SQLite3

/// Summary of a single local Antigravity usage telemetry collection pass.
public struct UsageCollectionResult: Sendable, Equatable {
    public let turns: [RawUsageTurn]
    public let scannedDatabases: Int
    public let scannedTranscripts: Int
    public let skippedBusyDatabases: Int
    public let cacheHits: Int
    public let collectedAt: Date
    /// Monotonic revision emitted by `AntigravityUsageCollector`; identical across 100% cache-hit scans
    /// so downstream consumers can skip O(N) array equality checks on `@MainActor`.
    public let contentRevision: UInt64?
    /// Read-only conversation metadata loaded and deduplicated from `<root>/conversation_summaries.db`.
    public let conversationMetadata: [String: UsageConversationMetadata]

    public init(
        turns: [RawUsageTurn],
        scannedDatabases: Int,
        scannedTranscripts: Int,
        skippedBusyDatabases: Int,
        cacheHits: Int,
        collectedAt: Date,
        contentRevision: UInt64? = nil,
        conversationMetadata: [String: UsageConversationMetadata] = [:]
    ) {
        self.turns = turns
        self.scannedDatabases = scannedDatabases
        self.scannedTranscripts = scannedTranscripts
        self.skippedBusyDatabases = skippedBusyDatabases
        self.cacheHits = cacheHits
        self.collectedAt = collectedAt
        self.contentRevision = contentRevision
        self.conversationMetadata = conversationMetadata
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
/// Persists ONLY price-free raw turns in `usage-cache.json` (`schemaVersion = 1`) keyed by composite WAL
/// fingerprint `(dbInode, dbMtimeNs, dbSize, walMtimeNs, walSize)` for DBs and `(inode, mtimeNs, size)`
/// for JSONL transcripts.
public actor AntigravityUsageCollector {
    public static let cacheSchemaVersion: Int = 3
    public static let maxDatabaseBudgetBytes: Int64 = 256 * 1024 * 1024
    public static let maxTranscriptBudgetBytes: Int64 = 256 * 1024 * 1024
    public static let maxBlobSizeBytes: Int = ProtobufWireReader.maxBlobSize
    public static let streamingChunkSize: Int = 64 * 1024
    private static let maxJSONLLineBytes: Int = 8 * 1024 * 1024
    private static let sqliteBusyTimeoutMs: Int32 = 100

    private static let logger = Logger(subsystem: "dev.himalaya.infra", category: "AntigravityUsageCollector")
    private static let plannerResponseBytes: [UInt8] = Array("PLANNER_RESPONSE".utf8)
    private static let doneBytes: [UInt8] = Array("DONE".utf8)
    private static let userInputBytes: [UInt8] = Array("USER_INPUT".utf8)
    private static let modelSelectionBytes: [UInt8] = Array("Model Selection".utf8)
    private static let iso8601FractionalStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private static let iso8601WholeStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: false)

    public let roots: [URL]
    public let cacheFileURL: URL?

    private struct DeduplicatedSnapshotCache {
        let liveDBKeys: Set<String>
        let liveTranscriptKeys: Set<String>
        let liveSummaryDBKeys: Set<String>
        let revision: UInt64
        let turns: [RawUsageTurn]
        let conversationMetadata: [String: UsageConversationMetadata]
    }

    private var inMemoryCache: UsageDiskCache?
    private var lastDeduplicatedSnapshot: DeduplicatedSnapshotCache?
    private var contentRevisionCounter: UInt64 = 0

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
            .appendingPathComponent("usage-cache.json", isDirectory: false)
    }

    /// Creates a new usage collector.
    ///
    /// - Parameters:
    ///   - roots: Antigravity data roots to inspect (defaults to `[~/.gemini/antigravity, ~/.gemini/antigravity-cli]`).
    ///   - cacheFileURL: Optional path for incremental `usage-cache.json` persistence.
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
        try Task.checkCancellation()

        var cache = try loadCacheIfNeeded()
        var cacheDirty = false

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
        var turnsContentChanged = false
        var summariesContentChanged = false

        var liveDBKeys: Set<String> = []
        liveDBKeys.reserveCapacity(discoveredDBs.count)

        var collectedTurns: [RawUsageTurn] = []

        // MARK: Path A — SQLite WAL + Protobuf
        for db in discoveredDBs {
            try Task.checkCancellation()
            guard let preflight = preflightDatabase(at: db.url) else {
                continue
            }
            let pathKey = db.url.standardizedFileURL.path
            liveDBKeys.insert(pathKey)

            if let cached = cache.databases[pathKey], cached.fingerprint == preflight.fingerprint {
                cacheHits += 1
                collectedTurns.append(contentsOf: cached.turns)
                continue
            }

            let readOutcome = readDatabaseTurns(
                at: db.url,
                conversationID: db.conversationID,
                clientSurface: db.clientSurface,
                preflight: preflight
            )

            switch readOutcome {
            case .success(let turns, let finalFingerprint):
                scannedDatabases += 1
                let previousTurns = cache.databases[pathKey]?.turns
                if previousTurns != turns {
                    turnsContentChanged = true
                }
                let entry = CachedDatabaseEntry(fingerprint: finalFingerprint, turns: turns)
                cache.databases[pathKey] = entry
                cacheDirty = true
                collectedTurns.append(contentsOf: turns)

            case .foreign(let finalFingerprint):
                scannedDatabases += 1
                if let prev = cache.databases[pathKey], !prev.turns.isEmpty {
                    turnsContentChanged = true
                }
                let entry = CachedDatabaseEntry(fingerprint: finalFingerprint, turns: [])
                cache.databases[pathKey] = entry
                cacheDirty = true

            case .busy:
                skippedBusyDatabases += 1
                Self.logger.warning(
                    "Skipped busy SQLite conversation DB at \(db.url.lastPathComponent, privacy: .public); preserving cached snapshot"
                )
                if let cached = cache.databases[pathKey] {
                    collectedTurns.append(contentsOf: cached.turns)
                }

            case .unreadable(let reason):
                Self.logger.warning(
                    "Failed reading SQLite conversation DB \(db.url.lastPathComponent, privacy: .public): \(reason, privacy: .public)"
                )
                if let cached = cache.databases[pathKey] {
                    collectedTurns.append(contentsOf: cached.turns)
                }
            }
        }

        // MARK: Path B — JSONL Streaming 64 KiB Pre-Filter
        var liveTranscriptKeys: Set<String> = []
        liveTranscriptKeys.reserveCapacity(discoveredTranscripts.count)

        for transcript in discoveredTranscripts {
            try Task.checkCancellation()
            guard let initialFingerprint = preflightTranscript(at: transcript.url) else {
                continue
            }
            let pathKey = transcript.url.standardizedFileURL.path
            liveTranscriptKeys.insert(pathKey)

            if let cached = cache.transcripts[pathKey], cached.fingerprint == initialFingerprint {
                cacheHits += 1
                collectedTurns.append(contentsOf: cached.turns)
                continue
            }

            switch readTranscriptTurnsStreaming(
                at: transcript.url,
                conversationID: transcript.conversationID,
                clientSurface: transcript.clientSurface
            ) {
            case .success(let turns, let actualFingerprint):
                scannedTranscripts += 1
                let previousTurns = cache.transcripts[pathKey]?.turns
                if previousTurns != turns {
                    turnsContentChanged = true
                }
                cache.transcripts[pathKey] = CachedTranscriptEntry(
                    fingerprint: actualFingerprint,
                    turns: turns
                )
                cacheDirty = true
                collectedTurns.append(contentsOf: turns)

            case .skipped(let reason):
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
        var collectedSummaryRows: [CachedSummaryRow] = []

        for summaryDB in discoveredSummaryDBs {
            try Task.checkCancellation()
            guard let preflight = preflightDatabase(at: summaryDB.url) else {
                continue
            }
            let pathKey = summaryDB.url.standardizedFileURL.path
            liveSummaryDBKeys.insert(pathKey)

            if let cached = cache.conversationSummaries[pathKey], cached.fingerprint == preflight.fingerprint {
                cacheHits += 1
                collectedSummaryRows.append(contentsOf: cached.rows)
                continue
            }

            let summaryOutcome = readConversationSummaries(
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
                cache.conversationSummaries[pathKey] = CachedSummaryDBEntry(
                    fingerprint: finalFingerprint,
                    rows: rows
                )
                cacheDirty = true
                collectedSummaryRows.append(contentsOf: rows)

            case .foreign(let finalFingerprint):
                if let prev = cache.conversationSummaries[pathKey], !prev.rows.isEmpty {
                    summariesContentChanged = true
                }
                cache.conversationSummaries[pathKey] = CachedSummaryDBEntry(
                    fingerprint: finalFingerprint,
                    rows: []
                )
                cacheDirty = true

            case .busy:
                skippedBusySummaryDBs += 1
                Self.logger.warning(
                    "Skipped busy conversation_summaries.db at \(summaryDB.url.path, privacy: .private); preserving cached metadata"
                )
                if let cached = cache.conversationSummaries[pathKey] {
                    collectedSummaryRows.append(contentsOf: cached.rows)
                }

            case .unreadable(let reason):
                Self.logger.warning(
                    "Failed reading conversation_summaries.db at \(summaryDB.url.path, privacy: .private): \(reason, privacy: .public)"
                )
                if let cached = cache.conversationSummaries[pathKey] {
                    collectedSummaryRows.append(contentsOf: cached.rows)
                }
            }
        }

        // MARK: Prune Deleted Files from Incremental Cache
        // Skip pruning whenever any root or subdirectory hit EACCES/EPERM so transient permission
        // failures never wipe cached telemetry history.
        if permissionDeniedPath == nil {
            let staleDBKeys = cache.databases.keys.filter { !liveDBKeys.contains($0) }
            if !staleDBKeys.isEmpty {
                for key in staleDBKeys {
                    if let removed = cache.databases.removeValue(forKey: key), !removed.turns.isEmpty {
                        turnsContentChanged = true
                    }
                }
                cacheDirty = true
            }

            let staleTranscriptKeys = cache.transcripts.keys.filter { !liveTranscriptKeys.contains($0) }
            if !staleTranscriptKeys.isEmpty {
                for key in staleTranscriptKeys {
                    if let removed = cache.transcripts.removeValue(forKey: key), !removed.turns.isEmpty {
                        turnsContentChanged = true
                    }
                }
                cacheDirty = true
            }

            let staleSummaryKeys = cache.conversationSummaries.keys.filter { !liveSummaryDBKeys.contains($0) }
            if !staleSummaryKeys.isEmpty {
                for key in staleSummaryKeys {
                    if let removed = cache.conversationSummaries.removeValue(forKey: key), !removed.rows.isEmpty {
                        summariesContentChanged = true
                    }
                }
                cacheDirty = true
            }
        } else {
            Self.logger.warning(
                "Skipping incremental cache pruning due to permission-denied path \(permissionDeniedPath ?? "", privacy: .private)"
            )
        }

        inMemoryCache = cache
        if cacheDirty, let cacheURL = cacheFileURL {
            try persistCache(cache, to: cacheURL)
        }

        let canReuseDeduplicatedSnapshot = !turnsContentChanged
            && !summariesContentChanged
            && skippedBusyDatabases == 0
            && skippedBusySummaryDBs == 0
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
                conversationMetadata: cachedSnap.conversationMetadata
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
        if permissionDeniedPath == nil && skippedBusyDatabases == 0 && skippedBusySummaryDBs == 0 {
            lastDeduplicatedSnapshot = DeduplicatedSnapshotCache(
                liveDBKeys: liveDBKeys,
                liveTranscriptKeys: liveTranscriptKeys,
                liveSummaryDBKeys: liveSummaryDBKeys,
                revision: nextRevision,
                turns: deduplicated,
                conversationMetadata: deduplicatedMetadata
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
            conversationMetadata: deduplicatedMetadata
        )
    }

    /// Resets the in-memory incremental cache (does not delete on-disk cache).
    public func resetInMemoryCache() {
        inMemoryCache = nil
        lastDeduplicatedSnapshot = nil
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
        let size: Int64
    }

    private struct DatabasePreflight: Sendable {
        let dbStat: FileStatSnapshot
        let walStat: FileStatSnapshot?
        let shmExists: Bool

        var fingerprint: DatabaseFingerprint {
            DatabaseFingerprint(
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

    private func preflightDatabase(at dbURL: URL) -> DatabasePreflight? {
        do {
            try AtomicFileStore.rejectIfSymlink(at: dbURL)
        } catch {
            Self.logger.warning(
                "Rejected DB with symlink ancestor at \(dbURL.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .private)"
            )
            return nil
        }

        let dbStat: FileStatSnapshot
        switch Self.lstatPath(dbURL.path) {
        case .regular(let snap):
            dbStat = snap
        case .rejectedSymlink:
            Self.logger.warning("Rejected symlinked SQLite DB at \(dbURL.lastPathComponent, privacy: .public)")
            return nil
        case .rejectedNonRegular(let mode):
            Self.logger.warning(
                "Rejected non-regular SQLite DB at \(dbURL.lastPathComponent, privacy: .public) (mode=\(mode, privacy: .public))"
            )
            return nil
        case .missing:
            return nil
        case .directory:
            return nil
        case .error(let code):
            Self.logger.warning(
                "lstat failed on SQLite DB \(dbURL.lastPathComponent, privacy: .public): errno=\(code, privacy: .public)"
            )
            return nil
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
            return nil
        case .rejectedNonRegular(let mode):
            Self.logger.warning(
                "Rejected non-regular SQLite WAL sidecar for \(dbURL.lastPathComponent, privacy: .public) (mode=\(mode, privacy: .public))"
            )
            return nil
        case .directory:
            Self.logger.warning("Rejected directory SQLite WAL sidecar for \(dbURL.lastPathComponent, privacy: .public)")
            return nil
        case .error(let code):
            Self.logger.warning(
                "lstat failed on SQLite WAL sidecar for \(dbURL.lastPathComponent, privacy: .public): errno=\(code, privacy: .public)"
            )
            return nil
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
            return nil
        case .rejectedNonRegular(let mode):
            Self.logger.warning(
                "Rejected non-regular SQLite SHM sidecar for \(dbURL.lastPathComponent, privacy: .public) (mode=\(mode, privacy: .public))"
            )
            return nil
        case .directory:
            Self.logger.warning("Rejected directory SQLite SHM sidecar for \(dbURL.lastPathComponent, privacy: .public)")
            return nil
        case .error(let code):
            Self.logger.warning(
                "lstat failed on SQLite SHM sidecar for \(dbURL.lastPathComponent, privacy: .public): errno=\(code, privacy: .public)"
            )
            return nil
        }

        let walSize = walStat?.size ?? 0
        let (combinedSize, overflow) = dbStat.size.addingReportingOverflow(walSize)
        guard !overflow, combinedSize <= Self.maxDatabaseBudgetBytes else {
            Self.logger.warning(
                "Skipped oversized SQLite DB \(dbURL.lastPathComponent, privacy: .public): db+wal=\(combinedSize, privacy: .public) exceeds \(Self.maxDatabaseBudgetBytes, privacy: .public)"
            )
            return nil
        }

        return DatabasePreflight(dbStat: dbStat, walStat: walStat, shmExists: shmExists)
    }

    private func captureIdleVerification(at dbURL: URL) -> IdleVerificationSnapshot? {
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

    private func preflightTranscript(at url: URL) -> TranscriptFingerprint? {
        do {
            try AtomicFileStore.rejectIfSymlink(at: url)
        } catch {
            Self.logger.warning(
                "Rejected transcript with symlink ancestor at \(url.path, privacy: .private): \(error.localizedDescription, privacy: .private)"
            )
            return nil
        }

        switch Self.lstatPath(url.path) {
        case .regular(let snap):
            guard snap.size <= Self.maxTranscriptBudgetBytes else {
                Self.logger.warning(
                    "Skipped oversized transcript at \(url.path, privacy: .private): \(snap.size, privacy: .public) bytes"
                )
                return nil
            }
            return TranscriptFingerprint(inode: snap.inode, mtimeNs: snap.mtimeNs, size: snap.size)
        case .rejectedSymlink:
            Self.logger.warning("Rejected symlinked transcript at \(url.path, privacy: .private)")
            return nil
        case .rejectedNonRegular(let mode):
            Self.logger.warning(
                "Rejected non-regular transcript at \(url.path, privacy: .private) (mode=\(mode, privacy: .public))"
            )
            return nil
        case .missing, .directory:
            return nil
        case .error(let code):
            Self.logger.warning("lstat failed on transcript \(url.path, privacy: .private): errno=\(code, privacy: .public)")
            return nil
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

    private static func makeStatSnapshot(_ st: stat) -> FileStatSnapshot {
        let sec = Int64(st.st_mtimespec.tv_sec)
        let nsec = Int64(st.st_mtimespec.tv_nsec)
        let (secNs, mulOverflow) = sec.multipliedReportingOverflow(by: 1_000_000_000)
        let mtimeNs: Int64
        if mulOverflow {
            mtimeNs = sec >= 0 ? Int64.max : Int64.min
        } else {
            let (sum, addOverflow) = secNs.addingReportingOverflow(nsec)
            mtimeNs = addOverflow ? (sec >= 0 ? Int64.max : Int64.min) : sum
        }
        return FileStatSnapshot(
            inode: UInt64(st.st_ino),
            mtimeNs: mtimeNs,
            size: Int64(st.st_size)
        )
    }

    // MARK: - Path A: SQLite Copy-Out & Lock-Free Protobuf Decoding

    private struct RawStepBlobRow: Sendable {
        let stepIndex: Int
        let metadataBlob: Data
    }

    private struct RawSQLiteSnapshot: Sendable {
        let steps: [RawStepBlobRow]
        let genMetadata: [Int: Data]
    }

    private enum SQLiteCopyOutOutcome {
        case snapshot(RawSQLiteSnapshot)
        case foreign
        case busy
        case error(String)
    }

    private enum DatabaseReadOutcome {
        case success(turns: [RawUsageTurn], fingerprint: DatabaseFingerprint)
        case foreign(fingerprint: DatabaseFingerprint)
        case busy
        case unreadable(String)
    }

    private func readDatabaseTurns(
        at dbURL: URL,
        conversationID: String,
        clientSurface: UsageClientSurface,
        preflight: DatabasePreflight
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
            let immutableOutcome = copyOutSQLiteBlobs(at: dbURL, immutable: true)
            let after = captureIdleVerification(at: dbURL)

            if after == before {
                switch immutableOutcome {
                case .snapshot(let raw):
                    let turns = decodeSQLiteSnapshot(raw, conversationID: conversationID, clientSurface: clientSurface)
                    return .success(turns: turns, fingerprint: preflight.fingerprint)
                case .foreign:
                    return .foreign(fingerprint: preflight.fingerprint)
                case .busy:
                    return .busy
                case .error(let detail):
                    return .unreadable(detail)
                }
            }

            // Host woke up the DB mid-read (e.g., created -wal/-shm or modified .db): discard immutable snapshot
            // and retry ONCE via normal read-only mode after re-validating symlinks & budget.
            Self.logger.info(
                "Idle DB \(dbURL.lastPathComponent, privacy: .public) changed during immutable read; retrying via normal read-only mode"
            )
            guard let refreshedPreflight = preflightDatabase(at: dbURL) else {
                return .unreadable("Database disappeared or failed safety check during retry")
            }
            return readDatabaseNormalReadOnly(
                at: dbURL,
                conversationID: conversationID,
                clientSurface: clientSurface,
                fingerprint: refreshedPreflight.fingerprint
            )
        }

        // -wal or -shm exists: strictly normal read-only mode; NEVER fall back to immutable=1.
        return readDatabaseNormalReadOnly(
            at: dbURL,
            conversationID: conversationID,
            clientSurface: clientSurface,
            fingerprint: preflight.fingerprint
        )
    }

    private func readDatabaseNormalReadOnly(
        at dbURL: URL,
        conversationID: String,
        clientSurface: UsageClientSurface,
        fingerprint: DatabaseFingerprint
    ) -> DatabaseReadOutcome {
        switch copyOutSQLiteBlobs(at: dbURL, immutable: false) {
        case .snapshot(let raw):
            // SQLite handle is already closed; decode all Protobuf blobs strictly outside any SQLite lock.
            let turns = decodeSQLiteSnapshot(raw, conversationID: conversationID, clientSurface: clientSurface)
            return .success(turns: turns, fingerprint: fingerprint)
        case .foreign:
            return .foreign(fingerprint: fingerprint)
        case .busy:
            return .busy
        case .error(let detail):
            return .unreadable(detail)
        }
    }

    private func copyOutSQLiteBlobs(at dbURL: URL, immutable: Bool) -> SQLiteCopyOutOutcome {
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

        // Bound SQLite's own internal value allocation strictly above maxBlobSizeBytes.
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
        let stepsSQL: String
        if hasStatusColumn {
            stepsSQL = """
            SELECT idx, length(metadata),
                   CASE WHEN typeof(metadata) = 'blob' AND length(metadata) <= ?1 THEN metadata END
            FROM main.steps
            WHERE step_type = 15 AND status = 3 AND metadata IS NOT NULL
            """
        } else {
            stepsSQL = """
            SELECT idx, length(metadata),
                   CASE WHEN typeof(metadata) = 'blob' AND length(metadata) <= ?1 THEN metadata END
            FROM main.steps
            WHERE step_type = 15 AND metadata IS NOT NULL
            """
        }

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
            return .snapshot(RawSQLiteSnapshot(steps: [], genMetadata: [:]))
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

        return .snapshot(RawSQLiteSnapshot(steps: rawSteps, genMetadata: genMap))
    }

    private enum TableColumnsOutcome {
        case columns(Set<String>)
        case busy
        case error(String)
    }

    private func inspectTableColumns(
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

    private func decodeSQLiteSnapshot(
        _ snapshot: RawSQLiteSnapshot,
        conversationID: String,
        clientSurface: UsageClientSurface
    ) -> [RawUsageTurn] {
        var turns: [RawUsageTurn] = []
        turns.reserveCapacity(snapshot.steps.count)
        let sessionUUID = UUID(uuidString: conversationID)

        for row in snapshot.steps {
            let stepMeta: AntigravityStepMetadataPayload
            do {
                stepMeta = try ProtobufWireReader.parseStepMetadata(
                    from: row.metadataBlob,
                    maxBlobSize: Self.maxBlobSizeBytes
                )
            } catch {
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

            var decodedGenMeta: AntigravityGenMetadataPayload?
            if let generationIndex = stepMeta.generationIndex,
               let genBlob = snapshot.genMetadata[generationIndex] {
                do {
                    decodedGenMeta = try ProtobufWireReader.parseGenMetadata(
                        from: genBlob,
                        maxBlobSize: Self.maxBlobSizeBytes
                    )
                } catch {
                    Self.logger.warning(
                        "Failed decoding gen_metadata.data protobuf (\(conversationID, privacy: .private) gen=\(generationIndex, privacy: .public)): \(String(describing: error), privacy: .public)"
                    )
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
                stepIndex: row.stepIndex,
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
                clientSurface: clientSurface
            )

            guard !turn.isEmptyUsage else {
                continue
            }
            turns.append(turn)
        }

        return turns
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

    private enum SummaryCopyOutOutcome {
        case rows([CachedSummaryRow])
        case foreign
        case busy
        case error(String)
    }

    private enum SummaryReadOutcome {
        case success(rows: [CachedSummaryRow], fingerprint: DatabaseFingerprint)
        case foreign(fingerprint: DatabaseFingerprint)
        case busy
        case unreadable(String)
    }

    private func readConversationSummaries(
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
            let after = captureIdleVerification(at: dbURL)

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
            guard let refreshedPreflight = preflightDatabase(at: dbURL) else {
                return .unreadable("conversation_summaries.db disappeared or failed safety check during retry")
            }
            return readConversationSummariesNormalReadOnly(
                at: dbURL,
                scanRootSurface: scanRootSurface,
                fingerprint: refreshedPreflight.fingerprint
            )
        }

        return readConversationSummariesNormalReadOnly(
            at: dbURL,
            scanRootSurface: scanRootSurface,
            fingerprint: preflight.fingerprint
        )
    }

    private func readConversationSummariesNormalReadOnly(
        at dbURL: URL,
        scanRootSurface: UsageClientSurface,
        fingerprint: DatabaseFingerprint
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

    private func copyOutConversationSummaries(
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

        let schemaOutcome = inspectTableColumns(handle, tableName: "conversation_summaries")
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

        var rows: [CachedSummaryRow] = []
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
                CachedSummaryRow(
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
        _ rows: [CachedSummaryRow],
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

        var grouped: [String: [CachedSummaryRow]] = [:]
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

    private static func summaryRowRichnessScore(_ row: CachedSummaryRow) -> Int {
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
        _ lhs: CachedSummaryRow,
        over rhs: CachedSummaryRow,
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

    // MARK: - Path B: JSONL 64 KiB Streaming Pre-Filter

    private enum TranscriptReadOutcome {
        case success(turns: [RawUsageTurn], fingerprint: TranscriptFingerprint)
        case skipped(String)
    }

    private func readTranscriptTurnsStreaming(
        at url: URL,
        conversationID: String,
        clientSurface: UsageClientSurface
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

        let fingerprint = TranscriptFingerprint(
            inode: statSnap.inode,
            mtimeNs: statSnap.mtimeNs,
            size: statSnap.size
        )

        var chunk = [UInt8](repeating: 0, count: Self.streamingChunkSize)
        var lineBuffer: [UInt8] = []
        lineBuffer.reserveCapacity(8 * 1024)
        var discardingOversizedLine = false
        var turnsByStepIndex: [Int: RawUsageTurn] = [:]
        var settingsModelsByStep: [(stepIndex: Int, model: String)] = []
        let decoder = JSONDecoder()

        func flushLine() {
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
                Self.logger.warning(
                    "Failed decoding matched JSONL line (\(conversationID, privacy: .private)): \(error.localizedDescription, privacy: .private)"
                )
                return
            }

            guard let stepIndex = dto.stepIndex, stepIndex >= 0 else {
                return
            }

            if dto.type == "USER_INPUT" {
                if let content = dto.content,
                   let selectedModel = Self.extractModelFromSettingsChange(content) {
                    settingsModelsByStep.append((stepIndex: stepIndex, model: selectedModel))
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
                    flushLine()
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
        }

        if !lineBuffer.isEmpty {
            flushLine()
        }

        // Inherit active `Model Selection` from prior USER_INPUT steps when a response omits `model`.
        let sortedSteps = turnsByStepIndex.keys.sorted()
        var turns: [RawUsageTurn] = []
        turns.reserveCapacity(sortedSteps.count)
        if settingsModelsByStep.isEmpty {
            for step in sortedSteps {
                if let turn = turnsByStepIndex[step] {
                    turns.append(turn)
                }
            }
        } else {
            settingsModelsByStep.sort { $0.stepIndex < $1.stepIndex }
            var switchIdx = 0
            var activeModel: String?
            for step in sortedSteps {
                while switchIdx < settingsModelsByStep.count && settingsModelsByStep[switchIdx].stepIndex <= step {
                    activeModel = settingsModelsByStep[switchIdx].model
                    switchIdx += 1
                }
                guard let turn = turnsByStepIndex[step] else { continue }
                if turn.rawModelID == "unknown", let inherited = activeModel {
                    turns.append(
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
                            clientSurface: turn.clientSurface
                        )
                    )
                } else {
                    turns.append(turn)
                }
            }
        }

        return .success(turns: turns, fingerprint: fingerprint)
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

    // MARK: - Incremental Price-Free Disk Cache (`usage-cache.json`)

    private struct DatabaseFingerprint: Codable, Equatable, Hashable, Sendable {
        let dbInode: UInt64
        let dbMtimeNs: Int64
        let dbSize: Int64
        let walMtimeNs: Int64?
        let walSize: Int64?
    }

    private struct TranscriptFingerprint: Codable, Equatable, Hashable, Sendable {
        let inode: UInt64
        let mtimeNs: Int64
        let size: Int64
    }

    private struct CachedDatabaseEntry: Codable, Equatable, Sendable {
        let fingerprint: DatabaseFingerprint
        let turns: [RawUsageTurn]
    }

    private struct CachedTranscriptEntry: Codable, Equatable, Sendable {
        let fingerprint: TranscriptFingerprint
        let turns: [RawUsageTurn]
    }

    private struct CachedSummaryRow: Codable, Equatable, Sendable {
        let metadata: UsageConversationMetadata
        let scanRootSurface: UsageClientSurface
        let appDataDir: String?
        let lastModifiedTime: String?
    }

    private struct CachedSummaryDBEntry: Codable, Equatable, Sendable {
        let fingerprint: DatabaseFingerprint
        let rows: [CachedSummaryRow]
    }

    private struct UsageDiskCache: Codable, Equatable, Sendable {
        let schemaVersion: Int
        var databases: [String: CachedDatabaseEntry]
        var transcripts: [String: CachedTranscriptEntry]
        var conversationSummaries: [String: CachedSummaryDBEntry]

        static var empty: UsageDiskCache {
            UsageDiskCache(
                schemaVersion: AntigravityUsageCollector.cacheSchemaVersion,
                databases: [:],
                transcripts: [:],
                conversationSummaries: [:]
            )
        }
    }

    private func loadCacheIfNeeded() throws -> UsageDiskCache {
        if let cached = inMemoryCache {
            return cached
        }
        guard let cacheURL = cacheFileURL else {
            let empty = UsageDiskCache.empty
            inMemoryCache = empty
            return empty
        }

        let rawData: Data
        do {
            rawData = try AtomicFileStore.readData(at: cacheURL)
        } catch let error as AtomicFileStoreError {
            switch error {
            case .openFailed(let code, _) where code == ENOENT:
                let empty = UsageDiskCache.empty
                inMemoryCache = empty
                return empty
            case .symlinkRejected(let path):
                Self.logger.error("Rejected symlink at usage cache path \(path, privacy: .private)")
                throw AntigravityUsageCollectorError.storageCorrupted("Symlink rejected at cache path \(path)")
            case .nonRegularFileRejected(let path):
                Self.logger.error("Rejected non-regular file at usage cache path \(path, privacy: .private)")
                throw AntigravityUsageCollectorError.storageCorrupted("Non-regular file at cache path \(path)")
            case .openFailed(let code, let path) where code == EACCES || code == EPERM:
                Self.logger.error("Permission denied reading usage cache at \(path, privacy: .private)")
                throw AntigravityUsageCollectorError.permissionDenied(path)
            default:
                Self.logger.warning(
                    "Failed reading usage cache at \(cacheURL.path, privacy: .private): \(error.localizedDescription, privacy: .private); rebuilding cache"
                )
                let empty = UsageDiskCache.empty
                inMemoryCache = empty
                return empty
            }
        } catch {
            Self.logger.warning(
                "Unexpected error reading usage cache at \(cacheURL.path, privacy: .private): \(error.localizedDescription, privacy: .private); rebuilding cache"
            )
            let empty = UsageDiskCache.empty
            inMemoryCache = empty
            return empty
        }

        do {
            let decoded = try JSONDecoder().decode(UsageDiskCache.self, from: rawData)
            guard decoded.schemaVersion == Self.cacheSchemaVersion else {
                Self.logger.info(
                    "Usage cache schema version \(decoded.schemaVersion, privacy: .public) != \(Self.cacheSchemaVersion, privacy: .public); rebuilding cache"
                )
                let empty = UsageDiskCache.empty
                inMemoryCache = empty
                return empty
            }
            inMemoryCache = decoded
            return decoded
        } catch {
            Self.logger.warning(
                "Corrupted usage cache JSON at \(cacheURL.path, privacy: .private): \(error.localizedDescription, privacy: .private); rebuilding cache"
            )
            let empty = UsageDiskCache.empty
            inMemoryCache = empty
            return empty
        }
    }

    private func persistCache(_ cache: UsageDiskCache, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let payload: Data
        do {
            payload = try encoder.encode(cache)
        } catch {
            Self.logger.error(
                "Failed encoding usage cache (keeping in-memory collection result): \(error.localizedDescription, privacy: .private)"
            )
            return
        }

        do {
            try AtomicFileStore.writeAtomically(payload, to: url, permissions: 0o600)
        } catch let error as AtomicFileStoreError {
            Self.logger.error(
                "Failed persisting usage cache at \(url.path, privacy: .private): \(error.localizedDescription, privacy: .private)"
            )
            switch error {
            case .symlinkRejected, .nonRegularFileRejected:
                // Symlink / non-regular tampering on `usage-cache.json` MUST remain a hard error.
                throw AntigravityUsageCollectorError.storageCorrupted(error.localizedDescription)
            default:
                // Ordinary disk-write I/O errors (e.g. ENOSPC, read-only volume) are non-fatal
                // so the already-collected in-memory telemetry is preserved cleanly.
                return
            }
        } catch {
            Self.logger.error(
                "Failed persisting usage cache at \(url.path, privacy: .private) (keeping in-memory collection result): \(error.localizedDescription, privacy: .private)"
            )
            return
        }
    }
}

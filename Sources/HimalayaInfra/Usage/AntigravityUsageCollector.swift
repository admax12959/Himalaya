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
    public let skippedBusySummaryDBs: Int
    public let cacheHits: Int
    public let collectedAt: Date
    public let contentRevision: UInt64?
    public let conversationMetadata: [String: UsageConversationMetadata]
    public let corruptedDatabases: Int
    public let protobufDecodeFailures: Int
    public let incrementalDatabaseReads: Int
    public let incrementalTranscriptReads: Int
    public let isPartialHydration: Bool

    public init(
        turns: [RawUsageTurn], scannedDatabases: Int, scannedTranscripts: Int,
        skippedBusyDatabases: Int, cacheHits: Int, collectedAt: Date,
        contentRevision: UInt64? = nil, conversationMetadata: [String: UsageConversationMetadata] = [:],
        skippedBusySummaryDBs: Int = 0, corruptedDatabases: Int = 0, protobufDecodeFailures: Int = 0,
        incrementalDatabaseReads: Int = 0, incrementalTranscriptReads: Int = 0, isPartialHydration: Bool = false
    ) {
        self.turns = turns; self.scannedDatabases = scannedDatabases; self.scannedTranscripts = scannedTranscripts
        self.skippedBusyDatabases = skippedBusyDatabases; self.skippedBusySummaryDBs = skippedBusySummaryDBs
        self.cacheHits = cacheHits; self.collectedAt = collectedAt; self.contentRevision = contentRevision
        self.conversationMetadata = conversationMetadata; self.corruptedDatabases = corruptedDatabases
        self.protobufDecodeFailures = protobufDecodeFailures; self.incrementalDatabaseReads = incrementalDatabaseReads
        self.incrementalTranscriptReads = incrementalTranscriptReads; self.isPartialHydration = isPartialHydration
    }
}

/// Typed error surface for `AntigravityUsageCollector`, mapped cleanly to `UsageScanErrorKind`.
public enum AntigravityUsageCollectorError: LocalizedError, Sendable, Equatable {
    case directoryUnavailable(String), permissionDenied(String), storageCorrupted(String), ioFailure(String)

    public var scanErrorKind: UsageScanErrorKind {
        switch self {
        case .directoryUnavailable: .directoryUnavailable
        case .permissionDenied: .permissionDenied
        case .storageCorrupted: .storageCorrupted
        case .ioFailure: .ioFailure
        }
    }

    public var errorDescription: String? {
        switch self {
        case .directoryUnavailable(let d): "Usage telemetry directory unavailable: \(d)"
        case .permissionDenied(let d): "Permission denied accessing usage telemetry: \(d)"
        case .storageCorrupted(let d): "Usage telemetry storage validation failed: \(d)"
        case .ioFailure(let d): "Usage telemetry I/O failure: \(d)"
        }
    }
}

/// Zero-write, host-safe local Antigravity telemetry collector.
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
    private static let plannerResponseBytes = Array("PLANNER_RESPONSE".utf8)
    private static let doneBytes = Array("DONE".utf8)
    private static let userInputBytes = Array("USER_INPUT".utf8)
    private static let modelSelectionBytes = Array("Model Selection".utf8)
    private static let iso8601FractionalStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private static let iso8601WholeStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: false)

    public nonisolated let roots: [URL]
    public nonisolated let cacheFileURL: URL?

    private struct DeduplicatedSnapshotCache {
        let liveDBKeys: Set<String>, liveTranscriptKeys: Set<String>, liveSummaryDBKeys: Set<String>
        let revision: UInt64, turns: [RawUsageTurn], conversationMetadata: [String: UsageConversationMetadata]
    }
    private struct NegativeCacheKey: Equatable, Sendable {
        let inode: UInt64, mtimeNs: Int64, ctimeNs: Int64, size: Int64
        let walInode: UInt64?, walMtimeNs: Int64?, walCtimeNs: Int64?, walSize: Int64?, shmExists: Bool
    }
    private enum NegativeCacheKind: Sendable { case corruptedDatabase, oversizedDatabase, skippedTranscript, oversizedTranscript }
    private struct NegativeCacheEntry: Sendable { let key: NegativeCacheKey, kind: NegativeCacheKind, reason: String }
    private struct DatabaseCursorSignature: Equatable, Sendable { let idxSum: Int64, metadataBytesSum: Int64 }

    private var cacheStore: UsageSQLiteCacheStore?
    private var inMemoryCache: UsageCacheSnapshot?
    private var inMemoryCursorSignatures: [String: DatabaseCursorSignature] = [:]
    private var lastDeduplicatedSnapshot: DeduplicatedSnapshotCache?
    private var contentRevisionCounter: UInt64 = 0
    private var negativeCache: [String: NegativeCacheEntry] = [:]

    public static func defaultRoots(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) -> [URL] {
        ["antigravity", "antigravity-cli", "antigravity-ide", "antigravity-acp"].map {
            homeDirectory.appendingPathComponent(".gemini/\($0)", isDirectory: true)
        }
    }

    public static func defaultCacheFileURL(paths: AppSupportPaths = AppSupportPaths()) -> URL {
        paths.rootURL.appendingPathComponent("usage", isDirectory: true).appendingPathComponent("usage-cache.sqlite", isDirectory: false)
    }

    public init(roots: [URL] = AntigravityUsageCollector.defaultRoots(), cacheFileURL: URL? = nil) {
        self.roots = roots; self.cacheFileURL = cacheFileURL
    }

    public func collect(now: Date = Date()) async throws -> UsageCollectionResult { try await collect(now: now, scope: .full) }

    public func collect(now: Date = Date(), scope: UsageCollectionScope) async throws -> UsageCollectionResult {
        try Task.checkCancellation()
        var cache = try loadCacheIfNeeded()
        var delta = UsageCacheDelta()

        let isWarmCache = (!cache.databases.isEmpty || !cache.transcripts.isEmpty) && !(cacheStore?.hasPendingRebuild ?? false)
        let recentCutoffNs: Int64? = switch scope {
        case .full: nil
        case .recentPriority(let w): isWarmCache ? nil : Self.recentCutoffNanoseconds(now: now, windowSeconds: w)
        }

        var discoveredDBs: [DiscoveredSource] = [], discoveredTranscripts: [DiscoveredSource] = [], discoveredSummaryDBs: [DiscoveredSummaryDB] = []
        var permissionDeniedPath: String?
        for root in roots {
            try Task.checkCancellation()
            let d = discoverSources(in: root)
            if permissionDeniedPath == nil { permissionDeniedPath = d.permissionDeniedPath }
            discoveredDBs.append(contentsOf: d.databases); discoveredTranscripts.append(contentsOf: d.transcripts)
            if let s = d.summaryDatabase { discoveredSummaryDBs.append(s) }
        }
        if discoveredDBs.isEmpty, discoveredTranscripts.isEmpty, let deniedPath = permissionDeniedPath {
            throw AntigravityUsageCollectorError.permissionDenied(deniedPath)
        }
        discoveredDBs.sort { $0.pathKey < $1.pathKey }
        discoveredTranscripts.sort { $0.pathKey < $1.pathKey }
        discoveredSummaryDBs.sort { $0.pathKey < $1.pathKey }

        var scannedDatabases = 0, scannedTranscripts = 0, skippedBusyDatabases = 0, skippedBusySummaryDBs = 0
        var cacheHits = 0, corruptedDatabases = 0, protobufDecodeFailures = 0
        var incrementalDatabaseReads = 0, incrementalTranscriptReads = 0, deferredColdSources = 0
        var turnsContentChanged = false, summariesContentChanged = false
        var changedConvIDs: Set<String> = []

        var liveDBKeys = Set<String>(); liveDBKeys.reserveCapacity(discoveredDBs.count)
        var discoveredDBConvIDs = Set<String>(); discoveredDBConvIDs.reserveCapacity(discoveredDBs.count)
        var liveTranscriptKeys = Set<String>(); liveTranscriptKeys.reserveCapacity(discoveredTranscripts.count)
        var seenNegativeCacheKeys = Set<String>()

        enum ScanWorkItem: Sendable {
            case database(index: Int, db: DiscoveredSource, pathKey: String, preflight: DatabasePreflight, cursor: DatabaseCursorContext?)
            case transcript(index: Int, transcript: DiscoveredSource, pathKey: String, negativeKey: NegativeCacheKey, incremental: TranscriptIncrementalContext?)
        }
        enum ScanWorkOutcome: Sendable {
            case database(index: Int, db: DiscoveredSource, pathKey: String, preflight: DatabasePreflight, outcome: DatabaseReadOutcome)
            case transcript(index: Int, transcript: DiscoveredSource, pathKey: String, negativeKey: NegativeCacheKey, prevPruned: String?, outcome: TranscriptReadOutcome)
        }

        var workItems: [ScanWorkItem] = []
        var dbCachedEntriesByIndex: [Int: (db: DiscoveredSource, entry: UsageCachedDatabaseEntry)] = [:]
        var dbNegativeCachedTurnsByIndex: [Int: [RawUsageTurn]] = [:]
        var unhealthyPathAConvIDs: Set<String> = []

        // MARK: Path A Preflight & Warm Cache Check
        for (index, db) in discoveredDBs.enumerated() {
            try Task.checkCancellation()
            let pathKey = db.pathKey
            switch Self.preflightDatabase(atPath: pathKey, dbName: db.fileName) {
            case .ignored: continue
            case .oversized(let dbStat, let walStat, let shmExists, let combinedSize):
                unhealthyPathAConvIDs.insert(db.conversationID)
                recordNegativeCacheIfNew(pathKey: pathKey, negKey: Self.makeNegativeKey(dbStat: dbStat, walStat: walStat, shmExists: shmExists),
                                         kind: .oversizedDatabase, reason: "db+wal=\(combinedSize) exceeds \(Self.maxDatabaseBudgetBytes)",
                                         logTarget: db.fileName, seenKeys: &seenNegativeCacheKeys)
            case .ready(let preflight):
                if let cutoffNs = recentCutoffNs, cache.databases[pathKey] == nil,
                   max(preflight.dbStat.mtimeNs, preflight.walStat?.mtimeNs ?? Int64.min) < cutoffNs {
                    deferredColdSources += 1; continue
                }
                liveDBKeys.insert(pathKey); discoveredDBConvIDs.insert(db.conversationID)
                let negKey = Self.makeNegativeKey(dbStat: preflight.dbStat, walStat: preflight.walStat, shmExists: preflight.shmExists)
                if let neg = matchNegativeCache(pathKey: pathKey, negKey: negKey, seenKeys: &seenNegativeCacheKeys) {
                    unhealthyPathAConvIDs.insert(db.conversationID)
                    if neg.kind == .corruptedDatabase { corruptedDatabases += 1 }
                    if let cached = cache.databases[pathKey] { dbNegativeCachedTurnsByIndex[index] = cached.turns }
                    continue
                }
                if let cached = cache.databases[pathKey], cached.fingerprint == preflight.fingerprint {
                    cacheHits += 1; dbCachedEntriesByIndex[index] = (db, cached); continue
                }
                workItems.append(.database(index: index, db: db, pathKey: pathKey, preflight: preflight,
                                           cursor: buildDatabaseCursor(for: pathKey, cached: cache.databases[pathKey], preflight: preflight)))
            }
        }

        // MARK: Path B Preflight & Warm Cache Check
        var transcriptCachedEntriesByIndex: [Int: (transcript: DiscoveredSource, pathKey: String, negativeKey: NegativeCacheKey, entry: UsageCachedTranscriptEntry)] = [:]
        var transcriptNegativeCachedTurnsByIndex: [Int: [RawUsageTurn]] = [:]

        for (index, transcript) in discoveredTranscripts.enumerated() {
            try Task.checkCancellation()
            let pathKey = transcript.pathKey
            switch Self.preflightTranscript(atPath: pathKey) {
            case .ignored: continue
            case .oversized(let statSnap):
                recordNegativeCacheIfNew(pathKey: pathKey, negKey: Self.makeNegativeKey(stat: statSnap),
                                         kind: .oversizedTranscript, reason: "Transcript exceeds 256 MiB budget (\(statSnap.size) bytes)",
                                         logTarget: pathKey, seenKeys: &seenNegativeCacheKeys)
            case .ready(let fp, let ctimeNs):
                if let cutoffNs = recentCutoffNs, cache.transcripts[pathKey] == nil, fp.mtimeNs < cutoffNs {
                    deferredColdSources += 1; continue
                }
                liveTranscriptKeys.insert(pathKey)
                let negKey = NegativeCacheKey(inode: fp.inode, mtimeNs: fp.mtimeNs, ctimeNs: ctimeNs, size: fp.size,
                                              walInode: nil, walMtimeNs: nil, walCtimeNs: nil, walSize: nil, shmExists: false)
                if matchNegativeCache(pathKey: pathKey, negKey: negKey, seenKeys: &seenNegativeCacheKeys) != nil {
                    if let cached = cache.transcripts[pathKey] { transcriptNegativeCachedTurnsByIndex[index] = cached.turns }
                    continue
                }
                var incremental: TranscriptIncrementalContext?
                if let cached = cache.transcripts[pathKey] {
                    let prunedLive = cached.prunedByDBConversationID.map { discoveredDBConvIDs.contains($0) } ?? true
                    if prunedLive && cached.fingerprint == fp {
                        cacheHits += 1; transcriptCachedEntriesByIndex[index] = (transcript, pathKey, negKey, cached); continue
                    }
                    if prunedLive, cached.fingerprint.inode == fp.inode, fp.size >= cached.parsedByteOffset, cached.parsedByteOffset > 0 {
                        incremental = TranscriptIncrementalContext(
                            cachedTurns: cached.turns, expectedInode: cached.fingerprint.inode,
                            startOffset: cached.parsedByteOffset, initialInheritedModel: cached.lastInheritedModel,
                            previousPrunedByDBConvID: cached.prunedByDBConversationID
                        )
                    }
                }
                workItems.append(.transcript(index: index, transcript: transcript, pathKey: pathKey, negativeKey: negKey, incremental: incremental))
            }
        }

        // Execute cold/dirty Path A + Path B reads concurrently (bounded 2...6 workers).
        @Sendable func runWorkItem(_ item: ScanWorkItem) async throws -> ScanWorkOutcome {
            try Task.checkCancellation()
            switch item {
            case .database(let index, let db, let pathKey, let preflight, let cursor):
                return .database(index: index, db: db, pathKey: pathKey, preflight: preflight,
                                 outcome: try await Self.readDatabaseTurnsWithRetry(at: db.url, conversationID: db.conversationID,
                                                                                   clientSurface: db.clientSurface, preflight: preflight, cursor: cursor))
            case .transcript(let index, let tr, let pathKey, let negKey, let inc):
                return .transcript(index: index, transcript: tr, pathKey: pathKey, negativeKey: negKey, prevPruned: inc?.previousPrunedByDBConvID,
                                   outcome: Self.readTranscriptTurnsStreaming(at: tr.url, conversationID: tr.conversationID,
                                                                              clientSurface: tr.clientSurface, incremental: inc))
            }
        }

        var dbOutcomesByIndex: [Int: (db: DiscoveredSource, pathKey: String, preflight: DatabasePreflight, outcome: DatabaseReadOutcome)] = [:]
        var transcriptOutcomesByIndex: [Int: (transcript: DiscoveredSource, pathKey: String, negativeKey: NegativeCacheKey, prevPruned: String?, outcome: TranscriptReadOutcome)] = [:]
        func recordOutcome(_ completed: ScanWorkOutcome) {
            switch completed {
            case .database(let i, let db, let pk, let pf, let o): dbOutcomesByIndex[i] = (db, pk, pf, o)
            case .transcript(let i, let tr, let pk, let nk, let pp, let o): transcriptOutcomesByIndex[i] = (tr, pk, nk, pp, o)
            }
        }

        if workItems.count == 1 {
            recordOutcome(try await runWorkItem(workItems[0]))
        } else if workItems.count > 1 {
            let maxConcurrency = min(max(2, ProcessInfo.processInfo.activeProcessorCount), 6)
            try await withThrowingTaskGroup(of: ScanWorkOutcome.self) { group in
                var nextItem = 0
                for _ in 0..<min(maxConcurrency, workItems.count) {
                    let item = workItems[nextItem]; nextItem += 1
                    group.addTask { try await runWorkItem(item) }
                }
                while let completed = try await group.next() {
                    recordOutcome(completed)
                    if nextItem < workItems.count {
                        let item = workItems[nextItem]; nextItem += 1
                        group.addTask { try await runWorkItem(item) }
                    }
                }
            }
        }

        // Merge Path A results deterministically.
        var healthyPathAConvIDs: Set<String> = []
        healthyPathAConvIDs.reserveCapacity(discoveredDBs.count)
        var pathADBsLostStepsConvIDs: Set<String> = []

        for index in discoveredDBs.indices {
            if let cached = dbCachedEntriesByIndex[index] {
                if !cached.entry.isForeign { healthyPathAConvIDs.insert(cached.db.conversationID) }
                continue
            }
            if dbNegativeCachedTurnsByIndex[index] != nil { continue }
            guard let completed = dbOutcomesByIndex[index] else { continue }
            let db = completed.db, pathKey = completed.pathKey
            switch completed.outcome {
            case .success(let turns, let finalFP, let maxStep, let stepCount, let sig, let isInc, let decodeFailures):
                scannedDatabases += 1; protobufDecodeFailures += decodeFailures
                if isInc { incrementalDatabaseReads += 1 }
                let prevTurns = cache.databases[pathKey]?.turns
                if prevTurns != turns {
                    turnsContentChanged = true
                    changedConvIDs.insert(db.conversationID)
                    for t in prevTurns ?? [] { changedConvIDs.insert(t.conversationID) }
                    if !isInc, let prev = prevTurns, !prev.isEmpty {
                        let curSteps = Set(turns.lazy.map(\.stepIndex))
                        if prev.contains(where: { !curSteps.contains($0.stepIndex) }) { pathADBsLostStepsConvIDs.insert(db.conversationID) }
                    }
                }
                let entry = UsageCachedDatabaseEntry(
                    fingerprint: finalFP, turns: turns, maxStepIndex: maxStep, completedStepCount: stepCount,
                    isForeign: false, cursorIdxSum: sig?.idxSum, cursorMetaBytesSum: sig?.metadataBytesSum
                )
                cache.databases[pathKey] = entry; delta.upsertedDatabases[pathKey] = entry; negativeCache.removeValue(forKey: pathKey)
                if let sig { inMemoryCursorSignatures[pathKey] = sig } else { inMemoryCursorSignatures.removeValue(forKey: pathKey) }
                healthyPathAConvIDs.insert(db.conversationID)
            case .foreign(let finalFP):
                scannedDatabases += 1
                if let prev = cache.databases[pathKey], !prev.turns.isEmpty {
                    turnsContentChanged = true; changedConvIDs.insert(db.conversationID); pathADBsLostStepsConvIDs.insert(db.conversationID)
                }
                let entry = UsageCachedDatabaseEntry(fingerprint: finalFP, turns: [], maxStepIndex: nil, completedStepCount: nil, isForeign: true)
                cache.databases[pathKey] = entry; inMemoryCursorSignatures.removeValue(forKey: pathKey)
                delta.upsertedDatabases[pathKey] = entry; negativeCache.removeValue(forKey: pathKey); unhealthyPathAConvIDs.insert(db.conversationID)
            case .busy:
                skippedBusyDatabases += 1; unhealthyPathAConvIDs.insert(db.conversationID)
                Self.logger.warning("Skipped busy SQLite conversation DB at \(db.url.lastPathComponent, privacy: .public)")
            case .disappeared:
                liveDBKeys.remove(pathKey); inMemoryCursorSignatures.removeValue(forKey: pathKey); unhealthyPathAConvIDs.insert(db.conversationID)
            case .unreadable(let reason):
                corruptedDatabases += 1; unhealthyPathAConvIDs.insert(db.conversationID); seenNegativeCacheKeys.insert(pathKey)
                let nk = Self.makeNegativeKey(dbStat: completed.preflight.dbStat, walStat: completed.preflight.walStat, shmExists: completed.preflight.shmExists)
                negativeCache[pathKey] = NegativeCacheEntry(key: nk, kind: .corruptedDatabase, reason: reason)
                Self.logger.warning("Failed reading SQLite conversation DB \(db.url.lastPathComponent, privacy: .public): \(reason, privacy: .public)")
            }
        }
        healthyPathAConvIDs.subtract(unhealthyPathAConvIDs)

        // Recover transcripts previously pruned against a degraded or truncated Path A DB.
        var rescanList: [(index: Int, transcript: DiscoveredSource, pathKey: String, negKey: NegativeCacheKey)] = []
        for (index, item) in transcriptCachedEntriesByIndex {
            if let pc = item.entry.prunedByDBConversationID, !healthyPathAConvIDs.contains(pc) || pathADBsLostStepsConvIDs.contains(pc) {
                rescanList.append((index, item.transcript, item.pathKey, item.negativeKey))
            }
        }
        for (index, item) in transcriptOutcomesByIndex {
            if let pp = item.prevPruned, case .success(_, _, _, _, let usedInc) = item.outcome, usedInc,
               !healthyPathAConvIDs.contains(pp) || pathADBsLostStepsConvIDs.contains(pp) {
                rescanList.append((index, item.transcript, item.pathKey, item.negativeKey))
            }
        }
        for item in rescanList {
            try Task.checkCancellation()
            if transcriptCachedEntriesByIndex.removeValue(forKey: item.index) != nil { cacheHits = max(0, cacheHits - 1) }
            transcriptOutcomesByIndex[item.index] = (
                item.transcript, item.pathKey, item.negKey, nil,
                Self.readTranscriptTurnsStreaming(at: item.transcript.url, conversationID: item.transcript.conversationID,
                                                  clientSurface: item.transcript.clientSurface, incremental: nil)
            )
        }

        // Lazily compute Path A step sets ONLY for conversations with newly scanned transcripts.
        var healthyPathATurnKeysByConv: [String: Set<Int>] = [:]
        if !transcriptOutcomesByIndex.isEmpty {
            let neededConvs = Set(transcriptOutcomesByIndex.values.compactMap {
                healthyPathAConvIDs.contains($0.transcript.conversationID) ? $0.transcript.conversationID : nil
            })
            if !neededConvs.isEmpty {
                for index in discoveredDBs.indices {
                    if let cached = dbCachedEntriesByIndex[index], !cached.entry.isForeign, neededConvs.contains(cached.db.conversationID) {
                        healthyPathATurnKeysByConv[cached.db.conversationID, default: []].formUnion(cached.entry.turns.lazy.map(\.stepIndex))
                    } else if let completed = dbOutcomesByIndex[index], neededConvs.contains(completed.db.conversationID),
                              case .success(let turns, _, _, _, _, _, _) = completed.outcome {
                        healthyPathATurnKeysByConv[completed.db.conversationID, default: []].formUnion(turns.lazy.map(\.stepIndex))
                    }
                }
            }
        }

        // Merge Path B results deterministically.
        for index in discoveredTranscripts.indices {
            if transcriptCachedEntriesByIndex[index] != nil || transcriptNegativeCachedTurnsByIndex[index] != nil { continue }
            guard let completed = transcriptOutcomesByIndex[index] else { continue }
            let tr = completed.transcript, pathKey = completed.pathKey
            switch completed.outcome {
            case .success(let turns, let actualFP, let newOffset, let newModel, let usedInc):
                scannedTranscripts += 1; if usedInc { incrementalTranscriptReads += 1 }
                let turnsToCache: [RawUsageTurn], newPruned: String?
                if let healthySteps = healthyPathATurnKeysByConv[tr.conversationID], !healthySteps.isEmpty {
                    turnsToCache = turns.filter { !healthySteps.contains($0.stepIndex) }
                    newPruned = (turnsToCache.count < turns.count || (usedInc && completed.prevPruned == tr.conversationID)) ? tr.conversationID : nil
                } else {
                    turnsToCache = turns; newPruned = nil
                }
                let prevTurns = cache.transcripts[pathKey]?.turns
                if prevTurns != turnsToCache {
                    turnsContentChanged = true; changedConvIDs.insert(tr.conversationID)
                    for t in prevTurns ?? [] { changedConvIDs.insert(t.conversationID) }
                }
                let entry = UsageCachedTranscriptEntry(
                    fingerprint: actualFP, turns: turnsToCache, parsedByteOffset: newOffset,
                    lastInheritedModel: newModel, prunedByDBConversationID: newPruned
                )
                cache.transcripts[pathKey] = entry; delta.upsertedTranscripts[pathKey] = entry; negativeCache.removeValue(forKey: pathKey)
            case .skipped(let reason):
                seenNegativeCacheKeys.insert(pathKey)
                negativeCache[pathKey] = NegativeCacheEntry(key: completed.negativeKey, kind: .skippedTranscript, reason: reason)
                Self.logger.warning("Skipped transcript \(tr.url.lastPathComponent, privacy: .public): \(reason, privacy: .public)")
            }
        }

        // MARK: Path C — Conversation Summaries Metadata
        var liveSummaryDBKeys = Set<String>(); liveSummaryDBKeys.reserveCapacity(discoveredSummaryDBs.count)
        var summaryCacheKeysForMaterialize: [String] = []

        for summaryDB in discoveredSummaryDBs {
            try Task.checkCancellation()
            let pathKey = summaryDB.pathKey
            switch Self.preflightDatabase(atPath: pathKey, dbName: "conversation_summaries.db") {
            case .ignored: continue
            case .oversized(let dbStat, let walStat, let shmExists, let combinedSize):
                recordNegativeCacheIfNew(pathKey: pathKey, negKey: Self.makeNegativeKey(dbStat: dbStat, walStat: walStat, shmExists: shmExists),
                                         kind: .oversizedDatabase, reason: "db+wal=\(combinedSize) exceeds \(Self.maxDatabaseBudgetBytes)",
                                         logTarget: pathKey, seenKeys: &seenNegativeCacheKeys)
            case .ready(let preflight):
                liveSummaryDBKeys.insert(pathKey)
                let negKey = Self.makeNegativeKey(dbStat: preflight.dbStat, walStat: preflight.walStat, shmExists: preflight.shmExists)
                if let neg = matchNegativeCache(pathKey: pathKey, negKey: negKey, seenKeys: &seenNegativeCacheKeys) {
                    if neg.kind == .corruptedDatabase { corruptedDatabases += 1 }
                    if cache.conversationSummaries[pathKey] != nil { summaryCacheKeysForMaterialize.append(pathKey) }
                    continue
                }
                if let cached = cache.conversationSummaries[pathKey], cached.fingerprint == preflight.fingerprint {
                    cacheHits += 1; summaryCacheKeysForMaterialize.append(pathKey); continue
                }
                switch try await Self.readConversationSummariesWithRetry(at: summaryDB.url, scanRootSurface: summaryDB.clientSurface, preflight: preflight) {
                case .success(let rows, let finalFP):
                    if cache.conversationSummaries[pathKey]?.rows != rows { summariesContentChanged = true }
                    let entry = UsageCachedSummaryDBEntry(fingerprint: finalFP, rows: rows)
                    cache.conversationSummaries[pathKey] = entry; delta.upsertedSummaries[pathKey] = entry
                    negativeCache.removeValue(forKey: pathKey); summaryCacheKeysForMaterialize.append(pathKey)
                case .foreign(let finalFP):
                    if let prev = cache.conversationSummaries[pathKey], !prev.rows.isEmpty { summariesContentChanged = true }
                    let entry = UsageCachedSummaryDBEntry(fingerprint: finalFP, rows: [])
                    cache.conversationSummaries[pathKey] = entry; delta.upsertedSummaries[pathKey] = entry; negativeCache.removeValue(forKey: pathKey)
                case .busy:
                    skippedBusySummaryDBs += 1
                    Self.logger.warning("Skipped busy conversation_summaries.db at \(summaryDB.url.path, privacy: .private)")
                    if cache.conversationSummaries[pathKey] != nil { summaryCacheKeysForMaterialize.append(pathKey) }
                case .disappeared: liveSummaryDBKeys.remove(pathKey)
                case .unreadable(let reason):
                    corruptedDatabases += 1; seenNegativeCacheKeys.insert(pathKey)
                    negativeCache[pathKey] = NegativeCacheEntry(key: negKey, kind: .corruptedDatabase, reason: reason)
                    Self.logger.warning("Failed reading conversation_summaries.db: \(reason, privacy: .public)")
                    if cache.conversationSummaries[pathKey] != nil { summaryCacheKeysForMaterialize.append(pathKey) }
                }
            }
        }

        let isPartialHydration = deferredColdSources > 0
        if permissionDeniedPath == nil && !isPartialHydration {
            delta.deletedDatabaseKeys.append(contentsOf: pruneStaleEntries(&cache.databases, liveKeys: liveDBKeys) { key, removed in
                inMemoryCursorSignatures.removeValue(forKey: key)
                if !removed.turns.isEmpty { turnsContentChanged = true; for t in removed.turns { changedConvIDs.insert(t.conversationID) } }
            })
            delta.deletedTranscriptKeys.append(contentsOf: pruneStaleEntries(&cache.transcripts, liveKeys: liveTranscriptKeys) { _, removed in
                if !removed.turns.isEmpty { turnsContentChanged = true; for t in removed.turns { changedConvIDs.insert(t.conversationID) } }
            })
            delta.deletedSummaryKeys.append(contentsOf: pruneStaleEntries(&cache.conversationSummaries, liveKeys: liveSummaryDBKeys) { _, removed in
                if !removed.rows.isEmpty { summariesContentChanged = true }
            })
            _ = pruneStaleEntries(&negativeCache, liveKeys: seenNegativeCacheKeys) { _, _ in }
        } else if let permissionDeniedPath {
            Self.logger.warning("Skipping incremental cache pruning due to permission-denied path \(permissionDeniedPath, privacy: .private)")
        }

        inMemoryCache = cache
        if let store = cacheStore, (!delta.isEmpty || (!isPartialHydration && store.hasPendingRebuild)) {
            try store.applyDelta(delta, fullSnapshotIfRebuilding: { cache })
        }

        func makeResult(turns: [RawUsageTurn], revision: UInt64, metadata: [String: UsageConversationMetadata]) -> UsageCollectionResult {
            UsageCollectionResult(
                turns: turns, scannedDatabases: scannedDatabases, scannedTranscripts: scannedTranscripts,
                skippedBusyDatabases: skippedBusyDatabases, cacheHits: cacheHits, collectedAt: now,
                contentRevision: revision, conversationMetadata: metadata, skippedBusySummaryDBs: skippedBusySummaryDBs,
                corruptedDatabases: corruptedDatabases, protobufDecodeFailures: protobufDecodeFailures,
                incrementalDatabaseReads: incrementalDatabaseReads, incrementalTranscriptReads: incrementalTranscriptReads,
                isPartialHydration: isPartialHydration
            )
        }

        let canReuseSnap = !isPartialHydration && !turnsContentChanged && !summariesContentChanged && permissionDeniedPath == nil
        if canReuseSnap, let cachedSnap = lastDeduplicatedSnapshot,
           cachedSnap.liveDBKeys == liveDBKeys, cachedSnap.liveTranscriptKeys == liveTranscriptKeys, cachedSnap.liveSummaryDBKeys == liveSummaryDBKeys {
            return makeResult(turns: cachedSnap.turns, revision: cachedSnap.revision, metadata: cachedSnap.conversationMetadata)
        }

        func collectSourceBuckets() -> [(convID: String, turns: [RawUsageTurn])] {
            var buckets: [(convID: String, turns: [RawUsageTurn])] = []
            buckets.reserveCapacity(discoveredDBs.count + discoveredTranscripts.count)
            for index in discoveredDBs.indices {
                let convID = discoveredDBs[index].conversationID
                if let cached = dbCachedEntriesByIndex[index] {
                    if !cached.entry.turns.isEmpty { buckets.append((convID, cached.entry.turns)) }
                } else if let negTurns = dbNegativeCachedTurnsByIndex[index], !negTurns.isEmpty {
                    buckets.append((convID, negTurns))
                } else if let completed = dbOutcomesByIndex[index] {
                    switch completed.outcome {
                    case .success(let turns, _, _, _, _, _, _):
                        if !turns.isEmpty { buckets.append((convID, turns)) }
                    case .busy, .unreadable:
                        if let cached = cache.databases[completed.pathKey], !cached.turns.isEmpty { buckets.append((convID, cached.turns)) }
                    case .foreign, .disappeared: break
                    }
                }
            }
            for index in discoveredTranscripts.indices {
                let convID = discoveredTranscripts[index].conversationID
                if let cached = transcriptCachedEntriesByIndex[index] {
                    if !cached.entry.turns.isEmpty { buckets.append((convID, cached.entry.turns)) }
                } else if let negTurns = transcriptNegativeCachedTurnsByIndex[index], !negTurns.isEmpty {
                    buckets.append((convID, negTurns))
                } else if let completed = transcriptOutcomesByIndex[index] {
                    switch completed.outcome {
                    case .success:
                        if let cached = cache.transcripts[completed.pathKey], !cached.turns.isEmpty { buckets.append((convID, cached.turns)) }
                    case .skipped:
                        if let cached = cache.transcripts[completed.pathKey], !cached.turns.isEmpty { buckets.append((convID, cached.turns)) }
                    }
                }
            }
            return buckets
        }

        let deduplicated: [RawUsageTurn]
        if !turnsContentChanged, !isPartialHydration, permissionDeniedPath == nil, let cachedSnap = lastDeduplicatedSnapshot {
            deduplicated = cachedSnap.turns
        } else {
            let buckets = collectSourceBuckets()
            if !isPartialHydration, permissionDeniedPath == nil, let cachedSnap = lastDeduplicatedSnapshot,
               !changedConvIDs.isEmpty, changedConvIDs.count <= 32 {
                let changedInput = buckets.flatMap { bucket in
                    changedConvIDs.contains(bucket.convID) || bucket.turns.contains(where: { changedConvIDs.contains($0.conversationID) })
                        ? bucket.turns : []
                }
                deduplicated = Self.incrementalMergeDeduplicatedTurns(
                    previousTurns: cachedSnap.turns, changedInput: changedInput, changedConversationIDs: changedConvIDs
                )
            } else {
                deduplicated = Self.deduplicateTurnBuckets(buckets)
            }
        }

        let deduplicatedMetadata: [String: UsageConversationMetadata]
        if !summariesContentChanged && !turnsContentChanged && !isPartialHydration && permissionDeniedPath == nil,
           let cachedMeta = lastDeduplicatedSnapshot?.conversationMetadata {
            deduplicatedMetadata = cachedMeta
        } else {
            var collectedSummaryRows: [UsageCachedSummaryRow] = []
            for key in summaryCacheKeysForMaterialize {
                if let entry = cache.conversationSummaries[key] { collectedSummaryRows.append(contentsOf: entry.rows) }
            }
            deduplicatedMetadata = Self.deduplicateConversationSummaries(collectedSummaryRows, turns: deduplicated)
        }

        contentRevisionCounter &+= 1
        if contentRevisionCounter == 0 { contentRevisionCounter = 1 }
        let nextRevision = contentRevisionCounter
        lastDeduplicatedSnapshot = (permissionDeniedPath == nil && !isPartialHydration)
            ? DeduplicatedSnapshotCache(liveDBKeys: liveDBKeys, liveTranscriptKeys: liveTranscriptKeys, liveSummaryDBKeys: liveSummaryDBKeys,
                                        revision: nextRevision, turns: deduplicated, conversationMetadata: deduplicatedMetadata)
            : nil
        return makeResult(turns: deduplicated, revision: nextRevision, metadata: deduplicatedMetadata)
    }

    private static func deduplicateTurnBuckets(_ buckets: [(convID: String, turns: [RawUsageTurn])]) -> [RawUsageTurn] {
        guard !buckets.isEmpty else { return [] }
        let sortedBuckets = buckets.sorted { $0.convID < $1.convID }
        var totalCount = 0
        var prevBucketConv: String?
        var canFastConcat = true

        for bucket in sortedBuckets {
            if let prev = prevBucketConv, prev == bucket.convID {
                canFastConcat = false
                break
            }
            prevBucketConv = bucket.convID
            var prevStep = Int.min
            for turn in bucket.turns {
                if turn.conversationID != bucket.convID || turn.stepIndex <= prevStep {
                    canFastConcat = false
                    break
                }
                prevStep = turn.stepIndex
            }
            if !canFastConcat { break }
            totalCount += bucket.turns.count
        }

        if canFastConcat {
            var result: [RawUsageTurn] = []
            result.reserveCapacity(totalCount)
            for bucket in sortedBuckets { result.append(contentsOf: bucket.turns) }
            return result
        }

        var flat: [RawUsageTurn] = []
        flat.reserveCapacity(buckets.reduce(0) { $0 + $1.turns.count })
        for bucket in buckets { flat.append(contentsOf: bucket.turns) }
        return UsageAggregator.deduplicateTurns(flat)
    }

    private static func incrementalMergeDeduplicatedTurns(
        previousTurns: [RawUsageTurn], changedInput: [RawUsageTurn], changedConversationIDs: Set<String>
    ) -> [RawUsageTurn] {
        let dedupedChanged = UsageAggregator.deduplicateTurns(changedInput)
        var result: [RawUsageTurn] = []; result.reserveCapacity(previousTurns.count + dedupedChanged.count)
        var i = 0, j = 0
        while i < previousTurns.count {
            let prev = previousTurns[i]
            if changedConversationIDs.contains(prev.conversationID) { i += 1; continue }
            while j < dedupedChanged.count && dedupedChanged[j].turnKey < prev.turnKey { result.append(dedupedChanged[j]); j += 1 }
            result.append(prev); i += 1
        }
        while j < dedupedChanged.count { result.append(dedupedChanged[j]); j += 1 }
        return result
    }

    private func buildDatabaseCursor(for pathKey: String, cached: UsageCachedDatabaseEntry?, preflight: DatabasePreflight) -> DatabaseCursorContext? {
        guard let cached, cached.fingerprint.dbInode == preflight.fingerprint.dbInode, !cached.isForeign,
              let prevCompleted = cached.completedStepCount, let prevSig = inMemoryCursorSignatures[pathKey] else { return nil }
        if (prevCompleted == 0 && cached.maxStepIndex == nil) || (prevCompleted > 0 && cached.maxStepIndex != nil) {
            return DatabaseCursorContext(cachedTurns: cached.turns, prevMaxStepIndex: cached.maxStepIndex, prevCompletedCount: prevCompleted, prevSignature: prevSig)
        }
        return nil
    }

    private func matchNegativeCache(pathKey: String, negKey: NegativeCacheKey, seenKeys: inout Set<String>) -> NegativeCacheEntry? {
        guard let existing = negativeCache[pathKey] else { return nil }
        if existing.key == negKey { seenKeys.insert(pathKey); return existing }
        negativeCache.removeValue(forKey: pathKey); return nil
    }

    private func recordNegativeCacheIfNew(pathKey: String, negKey: NegativeCacheKey, kind: NegativeCacheKind, reason: String, logTarget: String, seenKeys: inout Set<String>) {
        seenKeys.insert(pathKey)
        if negativeCache[pathKey]?.key == negKey { return }
        Self.logger.warning("Skipped oversized source \(logTarget, privacy: .private): \(reason, privacy: .public)")
        negativeCache[pathKey] = NegativeCacheEntry(key: negKey, kind: kind, reason: reason)
    }

    private func pruneStaleEntries<V>(_ dict: inout [String: V], liveKeys: Set<String>, onRemove: (String, V) -> Void) -> [String] {
        let stale = dict.keys.filter { !liveKeys.contains($0) }
        for k in stale { if let v = dict.removeValue(forKey: k) { onRemove(k, v) } }
        return stale
    }

    private static func recentCutoffNanoseconds(now: Date, windowSeconds: TimeInterval) -> Int64? {
        guard windowSeconds.isFinite else { return nil }
        let cutoffSeconds = now.timeIntervalSince1970 - max(0, windowSeconds)
        guard cutoffSeconds.isFinite else { return nil }
        let wholeSecDouble = floor(cutoffSeconds)
        if wholeSecDouble <= Double(Int64.min / 1_000_000_000) { return Int64.min }
        if wholeSecDouble >= Double(Int64.max / 1_000_000_000) { return Int64.max }
        let wholeSec = Int64(wholeSecDouble), fracNs = Int64(min(999_999_999, max(0, (cutoffSeconds - wholeSecDouble) * 1_000_000_000.0)))
        let (secNs, mulOv) = wholeSec.multipliedReportingOverflow(by: 1_000_000_000)
        if mulOv { return wholeSec >= 0 ? Int64.max : Int64.min }
        let (sum, addOv) = secNs.addingReportingOverflow(fracNs)
        return addOv ? (wholeSec >= 0 ? Int64.max : Int64.min) : sum
    }

    public func resetInMemoryCache() {
        cacheStore?.close(); cacheStore = nil; inMemoryCache = nil
        inMemoryCursorSignatures.removeAll(); lastDeduplicatedSnapshot = nil; negativeCache.removeAll()
    }

    internal static func makeImmutableReadOnlyURI(forPath path: String) -> String { SQLiteSupport.makeImmutableReadOnlyURI(forPath: path) }

    // MARK: - Discovery & POSIX Safety Guards

    private struct DiscoveredSource: Sendable { let url: URL, pathKey: String, fileName: String, conversationID: String, clientSurface: UsageClientSurface }
    private struct DiscoveredSummaryDB: Sendable { let url: URL, pathKey: String, clientSurface: UsageClientSurface }
    private struct RootDiscoveryResult: Sendable {
        var permissionDeniedPath: String?, databases: [DiscoveredSource] = [], transcripts: [DiscoveredSource] = [], summaryDatabase: DiscoveredSummaryDB?
        mutating func recordPermissionDenied(_ path: String) { if permissionDeniedPath == nil { permissionDeniedPath = path } }
    }
    private struct DatabasePreflight: Sendable {
        let dbStat: SQLiteSupport.FileStatSnapshot, walStat: SQLiteSupport.FileStatSnapshot?, shmExists: Bool
        var fingerprint: UsageDatabaseFingerprint {
            UsageDatabaseFingerprint(dbInode: dbStat.inode, dbMtimeNs: dbStat.mtimeNs, dbSize: dbStat.size, walMtimeNs: walStat?.mtimeNs, walSize: walStat?.size)
        }
        var isIdleWithoutSidecars: Bool { walStat == nil && !shmExists }
    }
    private enum DatabasePreflightResult: Sendable {
        case ready(DatabasePreflight), oversized(dbStat: SQLiteSupport.FileStatSnapshot, walStat: SQLiteSupport.FileStatSnapshot?, shmExists: Bool, combinedSize: Int64), ignored
    }
    private enum TranscriptPreflightResult: Sendable {
        case ready(UsageTranscriptFingerprint, ctimeNs: Int64), oversized(SQLiteSupport.FileStatSnapshot), ignored
    }
    private struct IdleVerificationSnapshot: Equatable, Sendable {
        let dbInode: UInt64, dbMtimeNs: Int64, dbSize: Int64, walExists: Bool, shmExists: Bool
    }

    private static func makeNegativeKey(dbStat: SQLiteSupport.FileStatSnapshot, walStat: SQLiteSupport.FileStatSnapshot?, shmExists: Bool) -> NegativeCacheKey {
        NegativeCacheKey(inode: dbStat.inode, mtimeNs: dbStat.mtimeNs, ctimeNs: dbStat.ctimeNs, size: dbStat.size,
                         walInode: walStat?.inode, walMtimeNs: walStat?.mtimeNs, walCtimeNs: walStat?.ctimeNs, walSize: walStat?.size, shmExists: shmExists)
    }
    private static func makeNegativeKey(stat: SQLiteSupport.FileStatSnapshot) -> NegativeCacheKey {
        NegativeCacheKey(inode: stat.inode, mtimeNs: stat.mtimeNs, ctimeNs: stat.ctimeNs, size: stat.size,
                         walInode: nil, walMtimeNs: nil, walCtimeNs: nil, walSize: nil, shmExists: false)
    }

    private static func verifyDirectory(_ url: URL, result: inout RootDiscoveryResult, logLabel: String) -> Bool {
        switch SQLiteSupport.lstatPath(url.path) {
        case .directory: return true
        case .rejectedSymlink: Self.logger.warning("Rejected symlinked \(logLabel, privacy: .public) at \(url.path, privacy: .private)"); return false
        case .error(let code) where code == EACCES || code == EPERM: result.recordPermissionDenied(url.path); return false
        default: return false
        }
    }

    private func discoverSources(in root: URL) -> RootDiscoveryResult {
        var result = RootDiscoveryResult()
        let stdRoot = root.standardizedFileURL
        let rootSurface = UsageClientSurface.fromRootName(stdRoot.lastPathComponent)
        do { try AtomicFileStore.rejectIfSymlink(at: stdRoot) }
        catch { Self.logger.warning("Rejected symlinked Antigravity root at \(stdRoot.path, privacy: .private)"); return result }
        guard Self.verifyDirectory(stdRoot, result: &result, logLabel: "Antigravity root") else { return result }

        let summaryDBURL = stdRoot.appendingPathComponent("conversation_summaries.db", isDirectory: false)
        let summaryPath = summaryDBURL.path
        switch SQLiteSupport.lstatPath(summaryPath) {
        case .regular: result.summaryDatabase = DiscoveredSummaryDB(url: summaryDBURL, pathKey: summaryPath, clientSurface: rootSurface)
        case .rejectedSymlink, .rejectedNonRegular: Self.logger.warning("Rejected symlink/non-regular conversation_summaries.db")
        case .error(let code): Self.logger.warning("lstat failed on conversation_summaries.db: errno=\(code, privacy: .public)")
        case .missing, .directory: break
        }

        let conversationsDir = stdRoot.appendingPathComponent("conversations", isDirectory: true)
        if Self.verifyDirectory(conversationsDir, result: &result, logLabel: "conversations directory") {
            let convDirPath = conversationsDir.path
            if let dir = opendir(convDirPath) {
                defer { closedir(dir) }
                let prefix = convDirPath == "/" ? "/" : convDirPath + "/"
                while let entry = readdir(dir) {
                    let namlen = Int(entry.pointee.d_namlen)
                    guard namlen > 3 else { continue }
                    let name: String? = withUnsafeBytes(of: entry.pointee.d_name) { raw in
                        let n = min(namlen, raw.count)
                        guard n > 3, raw[0] != 0x2E, raw[n - 3] == 0x2E,
                              (raw[n - 2] | 0x20) == 0x64, (raw[n - 1] | 0x20) == 0x62 else { return nil }
                        return String(decoding: raw.prefix(n), as: UTF8.self)
                    }
                    guard let name else { continue }
                    let convID = String(name.dropLast(3))
                    let pathKey = prefix + name
                    result.databases.append(DiscoveredSource(
                        url: URL(fileURLWithPath: pathKey, isDirectory: false),
                        pathKey: pathKey, fileName: name, conversationID: convID, clientSurface: rootSurface
                    ))
                }
            } else {
                let err = errno
                if err == EACCES || err == EPERM { result.recordPermissionDenied(convDirPath) }
                Self.logger.warning("Failed enumerating conversations directory: errno=\(err, privacy: .public)")
            }
        }

        let brainDir = stdRoot.appendingPathComponent("brain", isDirectory: true)
        if Self.verifyDirectory(brainDir, result: &result, logLabel: "brain directory") {
            do {
                for convDir in try FileManager.default.contentsOfDirectory(at: brainDir, includingPropertiesForKeys: nil, options: []) {
                    let convID = convDir.lastPathComponent
                    guard !convID.hasPrefix("."), !convID.isEmpty,
                          Self.verifyDirectory(convDir, result: &result, logLabel: "brain session directory") else { continue }
                    let sysGenDir = convDir.appendingPathComponent(".system_generated", isDirectory: true)
                    let logsDir = sysGenDir.appendingPathComponent("logs", isDirectory: true)
                    guard Self.verifyDirectory(sysGenDir, result: &result, logLabel: ".system_generated"),
                          Self.verifyDirectory(logsDir, result: &result, logLabel: "logs") else { continue }

                    for fileName in ["transcript_full.jsonl", "transcript.jsonl"] {
                        let candidate = logsDir.appendingPathComponent(fileName, isDirectory: false)
                        let candPath = candidate.path
                        switch SQLiteSupport.lstatPath(candPath) {
                        case .regular:
                            result.transcripts.append(DiscoveredSource(
                                url: candidate, pathKey: candPath, fileName: fileName, conversationID: convID, clientSurface: rootSurface
                            ))
                        case .rejectedSymlink, .rejectedNonRegular: Self.logger.warning("Rejected non-regular/symlink \(fileName, privacy: .public)")
                        case .error(let code) where code == EACCES || code == EPERM: result.recordPermissionDenied(candPath)
                        case .missing: continue
                        default: break
                        }
                        break
                    }
                }
            } catch {
                if Self.isPermissionDeniedError(error) { result.recordPermissionDenied(brainDir.path) }
                Self.logger.warning("Failed enumerating brain directory: \(error.localizedDescription, privacy: .private)")
            }
        }
        return result
    }

    private static func isPermissionDeniedError(_ error: any Error) -> Bool {
        var current: NSError? = error as NSError
        for _ in 0..<4 {
            guard let nsErr = current else { break }
            if nsErr.domain == NSCocoaErrorDomain && nsErr.code == NSFileReadNoPermissionError { return true }
            if nsErr.domain == NSPOSIXErrorDomain && (nsErr.code == Int(EACCES) || nsErr.code == Int(EPERM)) { return true }
            current = nsErr.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return false
    }

    private static func inspectSidecar(_ path: String, label: String, dbName: String) -> (exists: Bool, stat: SQLiteSupport.FileStatSnapshot?, valid: Bool) {
        switch SQLiteSupport.lstatPath(path) {
        case .missing: return (false, nil, true)
        case .regular(let snap): return (true, snap, true)
        default:
            Self.logger.warning("Rejected invalid SQLite \(label, privacy: .public) sidecar for \(dbName, privacy: .public)")
            return (false, nil, false)
        }
    }

    private static func preflightDatabase(at dbURL: URL, checkAncestors: Bool = true) -> DatabasePreflightResult {
        if checkAncestors { do { try AtomicFileStore.rejectIfSymlink(at: dbURL) } catch { return .ignored } }
        return preflightDatabase(atPath: dbURL.path, dbName: dbURL.lastPathComponent)
    }

    private static func preflightDatabase(atPath dbPath: String, dbName: String) -> DatabasePreflightResult {
        guard case .regular(let dbStat) = SQLiteSupport.lstatPath(dbPath) else { return .ignored }
        let wal = inspectSidecar(dbPath + "-wal", label: "WAL", dbName: dbName); guard wal.valid else { return .ignored }
        let shm = inspectSidecar(dbPath + "-shm", label: "SHM", dbName: dbName); guard shm.valid else { return .ignored }
        let (combinedSize, overflow) = dbStat.size.addingReportingOverflow(wal.stat?.size ?? 0)
        guard !overflow, combinedSize <= Self.maxDatabaseBudgetBytes else {
            return .oversized(dbStat: dbStat, walStat: wal.stat, shmExists: shm.exists, combinedSize: overflow ? Int64.max : combinedSize)
        }
        return .ready(DatabasePreflight(dbStat: dbStat, walStat: wal.stat, shmExists: shm.exists))
    }

    private static func captureIdleVerification(at dbURL: URL) -> IdleVerificationSnapshot? {
        guard case .regular(let dbStat) = SQLiteSupport.lstatPath(dbURL.path) else { return nil }
        let walExists: Bool = if case .missing = SQLiteSupport.lstatPath(dbURL.path + "-wal") { false } else { true }
        let shmExists: Bool = if case .missing = SQLiteSupport.lstatPath(dbURL.path + "-shm") { false } else { true }
        return IdleVerificationSnapshot(dbInode: dbStat.inode, dbMtimeNs: dbStat.mtimeNs, dbSize: dbStat.size, walExists: walExists, shmExists: shmExists)
    }

    private static func preflightTranscript(atPath path: String) -> TranscriptPreflightResult {
        guard case .regular(let snap) = SQLiteSupport.lstatPath(path) else { return .ignored }
        guard snap.size <= Self.maxTranscriptBudgetBytes else { return .oversized(snap) }
        return .ready(UsageTranscriptFingerprint(inode: snap.inode, mtimeNs: snap.mtimeNs, size: snap.size), ctimeNs: snap.ctimeNs)
    }

    // MARK: - Unified Path A & Path C Retry + Idle-Immutable Guard

    private enum PreflightRefreshOutcome<Outcome> { case ready(DatabasePreflight), terminal(Outcome) }

    private static func executeWithBusyRetryAndIdleGuard<Outcome>(
        at dbURL: URL, initialPreflight: DatabasePreflight, isBusy: (Outcome) -> Bool,
        onDisappeared: () -> Outcome, onOversized: (Int64) -> Outcome,
        onPreflightRefresh: (DatabasePreflight) -> Void = { _ in },
        attempt: (UsageDatabaseFingerprint, Bool) -> Outcome
    ) async throws -> Outcome {
        func refreshPreflight() -> PreflightRefreshOutcome<Outcome> {
            switch preflightDatabase(at: dbURL, checkAncestors: true) {
            case .ready(let refreshed): onPreflightRefresh(refreshed); return .ready(refreshed)
            case .oversized(_, _, _, let combined): return .terminal(onOversized(combined))
            case .ignored: return .terminal(onDisappeared())
            }
        }
        var currentPreflight = initialPreflight
        for attemptIdx in 0...Self.busyRetryBaseDelaysMs.count {
            try Task.checkCancellation()
            let outcome: Outcome
            if currentPreflight.isIdleWithoutSidecars {
                let before = IdleVerificationSnapshot(dbInode: currentPreflight.dbStat.inode, dbMtimeNs: currentPreflight.dbStat.mtimeNs,
                                                      dbSize: currentPreflight.dbStat.size, walExists: false, shmExists: false)
                let immutableOutcome = attempt(currentPreflight.fingerprint, true)
                if captureIdleVerification(at: dbURL) == before { outcome = immutableOutcome }
                else {
                    Self.logger.info("Idle DB \(dbURL.lastPathComponent, privacy: .public) changed during immutable read; retrying normal read-only")
                    switch refreshPreflight() {
                    case .ready(let refreshed): outcome = attempt(refreshed.fingerprint, false)
                    case .terminal(let early): return early
                    }
                }
            } else {
                outcome = attempt(currentPreflight.fingerprint, false)
            }
            guard isBusy(outcome), attemptIdx < Self.busyRetryBaseDelaysMs.count else { return outcome }
            try await Task.sleep(nanoseconds: (Self.busyRetryBaseDelaysMs[attemptIdx] + UInt64.random(in: 0...10)) * 1_000_000)
            try Task.checkCancellation()
            switch refreshPreflight() {
            case .ready(let refreshed): currentPreflight = refreshed
            case .terminal(let early): return early
            }
        }
        return attempt(currentPreflight.fingerprint, false)
    }

    // MARK: - Path A: SQLite Copy-Out, High-Water Cursor & Lock-Free Protobuf Decoding

    private struct DatabaseCursorContext: Sendable {
        let cachedTurns: [RawUsageTurn], prevMaxStepIndex: Int?, prevCompletedCount: Int, prevSignature: DatabaseCursorSignature
    }
    private struct RawStepBlobRow: Sendable { let stepIndex: Int, metadataBlob: Data }
    private struct RawSQLiteSnapshot: Sendable { let steps: [RawStepBlobRow], genMetadata: [Int: Data] }
    private enum SQLitePhase1Outcome: Sendable {
        case unchanged(maxStepIndex: Int?, completedStepCount: Int, signature: DatabaseCursorSignature)
        case deltaSteps(steps: [RawStepBlobRow], maxStepIndex: Int?, completedStepCount: Int, signature: DatabaseCursorSignature)
        case fullSnapshot(snapshot: RawSQLiteSnapshot, maxStepIndex: Int?, completedStepCount: Int?, signature: DatabaseCursorSignature?)
        case foreign, busy, error(String)
    }
    private enum GenMetadataFetchOutcome: Sendable { case found(genMap: [Int: Data], seenIndices: Set<Int>), busy, error(String) }
    private enum DatabaseReadOutcome: Sendable {
        case success(turns: [RawUsageTurn], fingerprint: UsageDatabaseFingerprint, maxStepIndex: Int?,
                     completedStepCount: Int?, signature: DatabaseCursorSignature?, isIncremental: Bool, protobufDecodeFailures: Int)
        case foreign(fingerprint: UsageDatabaseFingerprint), busy, disappeared, unreadable(String)
    }

    private static func mergeTurnsByStep(_ base: [RawUsageTurn], overridingWith delta: [RawUsageTurn]) -> [RawUsageTurn] {
        var byStep: [Int: RawUsageTurn] = [:]
        byStep.reserveCapacity(base.count + delta.count)
        for t in base { byStep[t.stepIndex] = t }
        for t in delta { byStep[t.stepIndex] = t }
        return byStep.keys.sorted().compactMap { byStep[$0] }
    }

    private static func readDatabaseTurnsWithRetry(
        at dbURL: URL, conversationID: String, clientSurface: UsageClientSurface,
        preflight: DatabasePreflight, cursor: DatabaseCursorContext?
    ) async throws -> DatabaseReadOutcome {
        var currentCursor = cursor, currentInode = preflight.fingerprint.dbInode
        return try await executeWithBusyRetryAndIdleGuard(
            at: dbURL, initialPreflight: preflight, isBusy: { if case .busy = $0 { return true }; return false },
            onDisappeared: { .disappeared }, onOversized: { .unreadable("Database exceeded size budget during retry (\($0) bytes)") },
            onPreflightRefresh: { if $0.fingerprint.dbInode != currentInode { currentCursor = nil; currentInode = $0.fingerprint.dbInode } },
            attempt: { fp, imm in readDatabaseAttempt(at: dbURL, conversationID: conversationID, clientSurface: clientSurface, fingerprint: fp, immutable: imm, cursor: currentCursor) }
        )
    }

    private static func readDatabaseAttempt(
        at dbURL: URL, conversationID: String, clientSurface: UsageClientSurface,
        fingerprint: UsageDatabaseFingerprint, immutable: Bool, cursor: DatabaseCursorContext?
    ) -> DatabaseReadOutcome {
        switch copyOutSQLiteIncrementalOrFull(at: dbURL, immutable: immutable, cursor: cursor) {
        case .unchanged(let maxStep, let count, let sig):
            return .success(turns: cursor?.cachedTurns ?? [], fingerprint: fingerprint, maxStepIndex: maxStep,
                            completedStepCount: count, signature: sig, isIncremental: true, protobufDecodeFailures: 0)
        case .deltaSteps(let deltaSteps, let maxStep, let count, let sig):
            let stepDecode = decodeStepMetadataBatch(deltaSteps, conversationID: conversationID)
            let genMap: [Int: Data]
            if !stepDecode.neededGenIndices.isEmpty {
                switch copyOutSelectedGenMetadata(at: dbURL, immutable: immutable, neededIndices: stepDecode.neededGenIndices) {
                case .found(let fetched, let seen) where stepDecode.neededGenIndices.isSubset(of: seen): genMap = fetched
                case .busy: return .busy
                default: return readDatabaseAttempt(at: dbURL, conversationID: conversationID, clientSurface: clientSurface, fingerprint: fingerprint, immutable: immutable, cursor: nil)
                }
            } else { genMap = [:] }
            let builtDelta = buildTurns(from: stepDecode.decodedSteps, genMetadata: genMap, conversationID: conversationID, clientSurface: clientSurface)
            return .success(turns: mergeTurnsByStep(cursor?.cachedTurns ?? [], overridingWith: builtDelta.turns), fingerprint: fingerprint,
                            maxStepIndex: maxStep, completedStepCount: count, signature: sig, isIncremental: true,
                            protobufDecodeFailures: stepDecode.decodeFailures + builtDelta.genDecodeFailures)
        case .fullSnapshot(let raw, let maxStep, let count, let sig):
            let decoded = decodeSQLiteSnapshot(raw, conversationID: conversationID, clientSurface: clientSurface)
            return .success(turns: decoded.turns, fingerprint: fingerprint, maxStepIndex: maxStep,
                            completedStepCount: count, signature: sig, isIncremental: false, protobufDecodeFailures: decoded.protobufDecodeFailures)
        case .foreign: return .foreign(fingerprint: fingerprint)
        case .busy: return .busy
        case .error(let detail): return .unreadable(detail)
        }
    }

    private enum ReadOnlyTxError: Error { case busy, error(String) }

    private static func withReadOnlySnapshot<T>(at dbURL: URL, immutable: Bool, body: (OpaquePointer) -> Result<T, ReadOnlyTxError>) -> Result<T, ReadOnlyTxError> {
        let maxLen = Int32(min(Self.maxBlobSizeBytes + 4096, Int(Int32.max)))
        let handle: OpaquePointer
        switch SQLiteSupport.openHandle(path: dbURL.path, flags: SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX,
                                        immutable: immutable, busyTimeoutMs: immutable ? nil : Self.sqliteBusyTimeoutMs, maxLengthLimit: maxLen) {
        case .success(let opened): handle = opened
        case .failure(.busy): return .failure(.busy)
        case .failure(.sqlite(_, let msg)): return .failure(.error(msg))
        }
        defer { _ = sqlite3_close_v2(handle) }
        let beginRC = sqlite3_exec(handle, "BEGIN DEFERRED", nil, nil, nil)
        guard beginRC == SQLITE_OK else {
            return .failure(SQLiteSupport.isBusyOrLocked(beginRC) ? .busy : .error(SQLiteSupport.errorMessage(on: handle, code: beginRC)))
        }
        defer { _ = sqlite3_exec(handle, "ROLLBACK", nil, nil, nil) }
        return body(handle)
    }

    private struct BlobRowBatch {
        var rows: [(index: Int, blob: Data?)] = [], idxSum: Int64 = 0, metaBytesSum: Int64 = 0, totalRowCount = 0, hasOverflowOrBadIdx = false
    }

    private static func fetchIndexedBlobs(
        handle: OpaquePointer, sql: String, columnLabel: String, trackSignature: Bool = false,
        allowEmptyBlob: Bool = true, bindExtra: ((OpaquePointer) -> Void)? = nil
    ) -> Result<BlobRowBatch, ReadOnlyTxError> {
        var stmt: OpaquePointer?
        defer { if let stmt { _ = sqlite3_finalize(stmt) } }
        let prepRC = sqlite3_prepare_v2(handle, sql, -1, &stmt, nil)
        guard prepRC == SQLITE_OK, let active = stmt else {
            return .failure(SQLiteSupport.isBusyOrLocked(prepRC) ? .busy : .error(SQLiteSupport.errorMessage(on: handle, code: prepRC)))
        }
        sqlite3_bind_int64(active, 1, Int64(Self.maxBlobSizeBytes))
        bindExtra?(active)

        var batch = BlobRowBatch()
        while true {
            let rc = sqlite3_step(active)
            if rc == SQLITE_DONE { break }
            if rc != SQLITE_ROW { return .failure(SQLiteSupport.isBusyOrLocked(rc) ? .busy : .error(SQLiteSupport.errorMessage(on: handle, code: rc))) }
            guard sqlite3_column_type(active, 0) == SQLITE_INTEGER,
                  let rowIndex = Int(exactly: sqlite3_column_int64(active, 0)), rowIndex >= 0 else {
                if trackSignature { batch.hasOverflowOrBadIdx = true; break }
                continue
            }
            let declaredLen = sqlite3_column_int64(active, 1)
            if trackSignature {
                let (s1, o1) = batch.idxSum.addingReportingOverflow(Int64(rowIndex) & 2_147_483_647)
                let (s2, o2) = batch.metaBytesSum.addingReportingOverflow(declaredLen)
                if o1 || o2 { batch.hasOverflowOrBadIdx = true; break }
                batch.idxSum = s1; batch.metaBytesSum = s2; batch.totalRowCount += 1
            }
            if declaredLen > Int64(Self.maxBlobSizeBytes) {
                Self.logger.warning("Skipped oversized \(columnLabel, privacy: .public) BLOB (\(declaredLen, privacy: .public) bytes) at idx=\(rowIndex, privacy: .public)")
                batch.rows.append((rowIndex, nil)); continue
            }
            if let blob = SQLiteSupport.columnBlobData(active, index: 2), blob.count <= Self.maxBlobSizeBytes, (allowEmptyBlob || !blob.isEmpty) {
                batch.rows.append((rowIndex, blob))
            } else {
                batch.rows.append((rowIndex, nil))
            }
        }
        return .success(batch)
    }

    private static func copyOutSQLiteIncrementalOrFull(at dbURL: URL, immutable: Bool, cursor: DatabaseCursorContext?) -> SQLitePhase1Outcome {
        let tx: Result<SQLitePhase1Outcome, ReadOnlyTxError> = withReadOnlySnapshot(at: dbURL, immutable: immutable) { handle in
            let stepsCols: Set<String>, genCols: Set<String>
            switch inspectTableColumns(handle, tableName: "steps") { case .success(let c): stepsCols = c; case .failure(let e): return .failure(e) }
            switch inspectTableColumns(handle, tableName: "gen_metadata") { case .success(let c): genCols = c; case .failure(let e): return .failure(e) }
            guard stepsCols.isSuperset(of: ["idx", "step_type", "metadata"]), genCols.isSuperset(of: ["idx", "data"]) else { return .success(.foreign) }

            let whereClause = stepsCols.contains("status")
                ? "step_type = 15 AND status = 3 AND metadata IS NOT NULL AND typeof(idx) = 'integer' AND idx >= 0"
                : "step_type = 15 AND metadata IS NOT NULL AND typeof(idx) = 'integer' AND idx >= 0"
            let aggSQL = "SELECT COUNT(*), MAX(idx), COALESCE(SUM(idx & 2147483647), 0), COALESCE(SUM(CASE WHEN typeof(metadata)='blob' THEN length(metadata) ELSE 0 END), 0) FROM main.steps WHERE \(whereClause)"

            var totalCount = 0, totalMaxIdx: Int?, currentSignature: DatabaseCursorSignature?, cursorMetaValid = false
            var aggStmt: OpaquePointer?; defer { if let aggStmt { _ = sqlite3_finalize(aggStmt) } }
            let aggPrep = sqlite3_prepare_v2(handle, aggSQL, -1, &aggStmt, nil)
            guard aggPrep == SQLITE_OK, let activeAgg = aggStmt else {
                return .failure(SQLiteSupport.isBusyOrLocked(aggPrep) ? .busy : .error(SQLiteSupport.errorMessage(on: handle, code: aggPrep)))
            }
            let aggStep = sqlite3_step(activeAgg)
            if aggStep == SQLITE_ROW {
                let rawCount = sqlite3_column_int64(activeAgg, 0)
                if rawCount >= 0, let exactCount = Int(exactly: rawCount),
                   sqlite3_column_type(activeAgg, 2) == SQLITE_INTEGER, sqlite3_column_type(activeAgg, 3) == SQLITE_INTEGER {
                    totalCount = exactCount
                    let sig = DatabaseCursorSignature(idxSum: sqlite3_column_int64(activeAgg, 2), metadataBytesSum: sqlite3_column_int64(activeAgg, 3))
                    if exactCount == 0 {
                        totalMaxIdx = nil; currentSignature = sig; cursorMetaValid = true
                    } else if sqlite3_column_type(activeAgg, 1) == SQLITE_INTEGER, let exactMax = Int(exactly: sqlite3_column_int64(activeAgg, 1)), exactMax >= 0 {
                        totalMaxIdx = exactMax; currentSignature = sig; cursorMetaValid = true
                    }
                }
            } else if aggStep != SQLITE_DONE {
                return .failure(SQLiteSupport.isBusyOrLocked(aggStep) ? .busy : .error(SQLiteSupport.errorMessage(on: handle, code: aggStep)))
            }

            if let cursor, cursorMetaValid, let currentSignature {
                if totalCount == cursor.prevCompletedCount && currentSignature == cursor.prevSignature,
                   (totalCount == 0 && cursor.prevMaxStepIndex == nil) || (totalCount > 0 && totalMaxIdx != nil && totalMaxIdx == cursor.prevMaxStepIndex) {
                    return .success(.unchanged(maxStepIndex: totalMaxIdx, completedStepCount: totalCount, signature: currentSignature))
                }
                if totalCount > cursor.prevCompletedCount, let prevMax = cursor.prevMaxStepIndex, let curMax = totalMaxIdx, curMax > prevMax {
                    let deltaSQL = "SELECT idx, CASE WHEN typeof(metadata)='blob' THEN length(metadata) ELSE 0 END, CASE WHEN typeof(metadata)='blob' AND length(metadata)<=?1 THEN metadata END FROM main.steps WHERE \(whereClause) AND idx > ?2"
                    switch fetchIndexedBlobs(handle: handle, sql: deltaSQL, columnLabel: "steps.metadata", trackSignature: true, bindExtra: { sqlite3_bind_int64($0, 2, Int64(prevMax)) }) {
                    case .failure(let err): return .failure(err)
                    case .success(let batch):
                        let (expIdx, o1) = cursor.prevSignature.idxSum.addingReportingOverflow(batch.idxSum)
                        let (expMeta, o2) = cursor.prevSignature.metadataBytesSum.addingReportingOverflow(batch.metaBytesSum)
                        if !batch.hasOverflowOrBadIdx && !o1 && !o2 && cursor.prevCompletedCount + batch.totalRowCount == totalCount
                            && expIdx == currentSignature.idxSum && expMeta == currentSignature.metadataBytesSum {
                            return .success(.deltaSteps(steps: batch.rows.compactMap { r in r.blob.map { RawStepBlobRow(stepIndex: r.index, metadataBlob: $0) } },
                                                        maxStepIndex: curMax, completedStepCount: totalCount, signature: currentSignature))
                        }
                    }
                }
            }

            let stepsSQL = "SELECT idx, length(metadata), CASE WHEN typeof(metadata)='blob' AND length(metadata)<=?1 THEN metadata END FROM main.steps WHERE \(whereClause)"
            let rawSteps: [RawStepBlobRow]
            switch fetchIndexedBlobs(handle: handle, sql: stepsSQL, columnLabel: "steps.metadata") {
            case .failure(let err): return .failure(err)
            case .success(let batch): rawSteps = batch.rows.compactMap { r in r.blob.map { RawStepBlobRow(stepIndex: r.index, metadataBlob: $0) } }
            }
            if rawSteps.isEmpty {
                return .success(.fullSnapshot(snapshot: RawSQLiteSnapshot(steps: [], genMetadata: [:]),
                                              maxStepIndex: cursorMetaValid ? totalMaxIdx : nil,
                                              completedStepCount: cursorMetaValid ? totalCount : nil,
                                              signature: cursorMetaValid ? currentSignature : nil))
            }

            let genSQL = "SELECT idx, length(data), CASE WHEN typeof(data)='blob' AND length(data)<=?1 THEN data END FROM main.gen_metadata WHERE data IS NOT NULL"
            var genMap: [Int: Data] = [:]; genMap.reserveCapacity(rawSteps.count)
            switch fetchIndexedBlobs(handle: handle, sql: genSQL, columnLabel: "gen_metadata.data", allowEmptyBlob: false) {
            case .failure(let err): return .failure(err)
            case .success(let batch): for row in batch.rows { if let b = row.blob { genMap[row.index] = b } }
            }
            return .success(.fullSnapshot(snapshot: RawSQLiteSnapshot(steps: rawSteps, genMetadata: genMap),
                                          maxStepIndex: cursorMetaValid ? totalMaxIdx : nil,
                                          completedStepCount: cursorMetaValid ? totalCount : nil,
                                          signature: cursorMetaValid ? currentSignature : nil))
        }
        switch tx { case .success(let o): return o; case .failure(.busy): return .busy; case .failure(.error(let m)): return .error(m) }
    }

    private static func copyOutSelectedGenMetadata(at dbURL: URL, immutable: Bool, neededIndices: Set<Int>) -> GenMetadataFetchOutcome {
        guard !neededIndices.isEmpty else { return .found(genMap: [:], seenIndices: []) }
        let sortedIndices = neededIndices.sorted()
        let tx: Result<GenMetadataFetchOutcome, ReadOnlyTxError> = withReadOnlySnapshot(at: dbURL, immutable: immutable) { handle in
            var genMap: [Int: Data] = [:]; genMap.reserveCapacity(sortedIndices.count)
            var seenIndices = Set<Int>(); seenIndices.reserveCapacity(sortedIndices.count)
            var start = 0
            while start < sortedIndices.count {
                let end = min(start + Self.maxGenMetadataChunkSize, sortedIndices.count), chunk = sortedIndices[start..<end]
                let placeholders = (0..<chunk.count).map { "?\($0 + 2)" }.joined(separator: ",")
                let sql = "SELECT idx, length(data), CASE WHEN typeof(data)='blob' AND length(data)<=?1 THEN data END FROM main.gen_metadata WHERE data IS NOT NULL AND idx IN (\(placeholders))"
                switch fetchIndexedBlobs(handle: handle, sql: sql, columnLabel: "gen_metadata.data", allowEmptyBlob: false, bindExtra: { stmt in
                    for (offset, genIdx) in chunk.enumerated() { sqlite3_bind_int64(stmt, Int32(offset + 2), Int64(genIdx)) }
                }) {
                case .failure(let err): return .failure(err)
                case .success(let batch): for r in batch.rows { seenIndices.insert(r.index); if let b = r.blob { genMap[r.index] = b } }
                }
                start = end
            }
            return .success(.found(genMap: genMap, seenIndices: seenIndices))
        }
        switch tx { case .success(let o): return o; case .failure(.busy): return .busy; case .failure(.error(let m)): return .error(m) }
    }

    private static func inspectTableColumns(_ handle: OpaquePointer, tableName: String) -> Result<Set<String>, ReadOnlyTxError> {
        var stmt: OpaquePointer?; defer { if let stmt { _ = sqlite3_finalize(stmt) } }
        let prep = sqlite3_prepare_v2(handle, "PRAGMA main.table_info('\(tableName)')", -1, &stmt, nil)
        guard prep == SQLITE_OK, let active = stmt else {
            return .failure(SQLiteSupport.isBusyOrLocked(prep) ? .busy : .error(SQLiteSupport.errorMessage(on: handle, code: prep)))
        }
        var cols: Set<String> = []
        while true {
            let rc = sqlite3_step(active)
            if rc == SQLITE_DONE { return .success(cols) }
            if rc != SQLITE_ROW { return .failure(SQLiteSupport.isBusyOrLocked(rc) ? .busy : .error(SQLiteSupport.errorMessage(on: handle, code: rc))) }
            if let colName = SQLiteSupport.columnText(active, index: 1) { cols.insert(colName.lowercased()) }
        }
    }

    private struct DecodedStepMetadataBatch {
        let decodedSteps: [(stepIndex: Int, meta: AntigravityStepMetadataPayload)], neededGenIndices: Set<Int>, decodeFailures: Int
    }

    private static func decodeStepMetadataBatch(_ rawSteps: [RawStepBlobRow], conversationID: String) -> DecodedStepMetadataBatch {
        var decoded: [(stepIndex: Int, meta: AntigravityStepMetadataPayload)] = []; decoded.reserveCapacity(rawSteps.count)
        var neededGen = Set<Int>(), failures = 0
        let sessionUUID = UUID(uuidString: conversationID)
        for row in rawSteps {
            let meta: AntigravityStepMetadataPayload
            do { meta = try ProtobufWireReader.parseStepMetadata(from: row.metadataBlob, maxBlobSize: Self.maxBlobSizeBytes) }
            catch { failures += 1; Self.logger.warning("Failed decoding steps.metadata protobuf (\(conversationID, privacy: .private) step=\(row.stepIndex, privacy: .public))"); continue }
            if let src = meta.sourceSession, let origin = UUID(uuidString: src), origin != sessionUUID { continue }
            if let genIdx = meta.generationIndex { neededGen.insert(genIdx) }
            decoded.append((row.stepIndex, meta))
        }
        return DecodedStepMetadataBatch(decodedSteps: decoded, neededGenIndices: neededGen, decodeFailures: failures)
    }

    private static func buildTurns(
        from decodedSteps: [(stepIndex: Int, meta: AntigravityStepMetadataPayload)],
        genMetadata: [Int: Data], conversationID: String, clientSurface: UsageClientSurface
    ) -> (turns: [RawUsageTurn], genDecodeFailures: Int) {
        var turns: [RawUsageTurn] = []; turns.reserveCapacity(decodedSteps.count)
        var genCache: [Int: AntigravityGenMetadataPayload?] = [:], genFailures = 0

        for entry in decodedSteps {
            let stepMeta = entry.meta
            var genMeta: AntigravityGenMetadataPayload?
            if let genIdx = stepMeta.generationIndex {
                if let cached = genCache[genIdx] { genMeta = cached }
                else if let blob = genMetadata[genIdx] {
                    do { let parsed = try ProtobufWireReader.parseGenMetadata(from: blob, maxBlobSize: Self.maxBlobSizeBytes); genCache[genIdx] = parsed; genMeta = parsed }
                    catch { genFailures += 1; genCache[genIdx] = nil; Self.logger.warning("Failed decoding gen_metadata.data (\(conversationID, privacy: .private) gen=\(genIdx, privacy: .public))") }
                }
            }

            let inTok: Int64, outTok: Int64, thinkTok: Int64?, crTok: Int64, cwTok: Int64, hasExplicit: Bool
            if let su = stepMeta.stepUsage {
                inTok = su.inputTokens; outTok = su.effectiveOutputTokens; thinkTok = su.thinkingTokens
                crTok = su.cacheReadTokens; cwTok = su.cacheWriteTokens; hasExplicit = su.hasExplicitCacheFields
            } else if let gm = genMeta, gm.hasUsageField {
                inTok = gm.inputTokens; outTok = gm.outputTokens > 0 ? gm.outputTokens : (gm.thinkingTokens ?? 0) + (gm.responseOutputTokens ?? 0)
                thinkTok = gm.thinkingTokens; crTok = gm.cacheReadTokens; cwTok = gm.cacheWriteTokens; hasExplicit = gm.hasExplicitCacheFields
            } else { continue }

            let canonical = trimmedNonEmpty(genMeta?.canonicalModel), display = trimmedNonEmpty(genMeta?.displayLabel)
            let turn = RawUsageTurn(
                conversationID: conversationID, stepIndex: entry.stepIndex, timestamp: stepMeta.timestamp,
                rawModelID: canonical ?? display ?? "unknown", displayLabel: display,
                inputTokens: inTok, outputTokens: outTok, thinkingTokens: thinkTok, cacheReadTokens: crTok, cacheWriteTokens: cwTok, cacheWrite1hTokens: 0,
                ttftMs: genMeta?.ttftMs, streamingMs: genMeta?.streamingMs, hasNativeTiming: genMeta?.ttftMs != nil || genMeta?.streamingMs != nil,
                hasExplicitCacheFields: hasExplicit, source: .sqliteProtobuf, responseID: genMeta?.responseId,
                generationIndex: stepMeta.generationIndex, clientSurface: clientSurface
            )
            if !turn.isEmptyUsage { turns.append(turn) }
        }
        turns.sort { $0.stepIndex < $1.stepIndex }
        return (turns, genFailures)
    }

    private static func decodeSQLiteSnapshot(_ snapshot: RawSQLiteSnapshot, conversationID: String, clientSurface: UsageClientSurface) -> (turns: [RawUsageTurn], protobufDecodeFailures: Int) {
        let batch = decodeStepMetadataBatch(snapshot.steps, conversationID: conversationID)
        let built = buildTurns(from: batch.decodedSteps, genMetadata: snapshot.genMetadata, conversationID: conversationID, clientSurface: clientSurface)
        return (built.turns, batch.decodeFailures + built.genDecodeFailures)
    }

    // MARK: - Path C: Read-Only Conversation Summaries Metadata

    private enum SummaryReadOutcome: Sendable {
        case success(rows: [UsageCachedSummaryRow], fingerprint: UsageDatabaseFingerprint), foreign(fingerprint: UsageDatabaseFingerprint), busy, disappeared, unreadable(String)
    }

    private static func readConversationSummariesWithRetry(at dbURL: URL, scanRootSurface: UsageClientSurface, preflight: DatabasePreflight) async throws -> SummaryReadOutcome {
        try await executeWithBusyRetryAndIdleGuard(
            at: dbURL, initialPreflight: preflight, isBusy: { if case .busy = $0 { return true }; return false },
            onDisappeared: { .disappeared }, onOversized: { .unreadable("conversation_summaries.db exceeded size budget during retry (\($0) bytes)") },
            attempt: { fp, imm in copyOutConversationSummaries(at: dbURL, scanRootSurface: scanRootSurface, fingerprint: fp, immutable: imm) }
        )
    }

    private static func copyOutConversationSummaries(
        at dbURL: URL, scanRootSurface: UsageClientSurface, fingerprint: UsageDatabaseFingerprint, immutable: Bool
    ) -> SummaryReadOutcome {
        let tx: Result<SummaryReadOutcome, ReadOnlyTxError> = withReadOnlySnapshot(at: dbURL, immutable: immutable) { handle in
            let cols: Set<String>
            switch inspectTableColumns(handle, tableName: "conversation_summaries") { case .success(let c): cols = c; case .failure(let e): return .failure(e) }
            guard cols.contains("conversation_id") else { return .success(.foreign(fingerprint: fingerprint)) }
            func col(_ name: String, expr: String? = nil) -> String { cols.contains(name) ? (expr ?? name) : "NULL" }
            let sql = "SELECT conversation_id, \(col("title")), \(col("workspace_uris")), \(col("parent_conversation_id")), \(cols.contains("nesting_depth") ? "nesting_depth" : "0"), \(col("agent_name")), \(col("last_modified_time", expr: "CAST(last_modified_time AS TEXT)")), \(col("app_data_dir")) FROM main.conversation_summaries WHERE conversation_id IS NOT NULL"

            var stmt: OpaquePointer?; defer { if let stmt { _ = sqlite3_finalize(stmt) } }
            let prep = sqlite3_prepare_v2(handle, sql, -1, &stmt, nil)
            guard prep == SQLITE_OK, let active = stmt else {
                return .failure(SQLiteSupport.isBusyOrLocked(prep) ? .busy : .error(SQLiteSupport.errorMessage(on: handle, code: prep)))
            }
            var rows: [UsageCachedSummaryRow] = []
            while true {
                let rc = sqlite3_step(active)
                if rc == SQLITE_DONE { break }
                if rc != SQLITE_ROW { return .failure(SQLiteSupport.isBusyOrLocked(rc) ? .busy : .error(SQLiteSupport.errorMessage(on: handle, code: rc))) }
                guard let convID = readSQLiteTextColumn(active, index: 0) else { continue }
                let depth: Int = switch sqlite3_column_type(active, 4) {
                case SQLITE_INTEGER: min(64, max(0, Int(clamping: sqlite3_column_int64(active, 4))))
                case SQLITE_TEXT: readSQLiteTextColumn(active, index: 4).flatMap(Int.init).map { min(64, max(0, $0)) } ?? 0
                default: 0
                }
                let meta = UsageConversationMetadata(
                    conversationID: convID, title: readSQLiteTextColumn(active, index: 1),
                    workspaceURI: parsePreferredWorkspaceURI(from: readSQLiteTextColumn(active, index: 2)),
                    parentConversationID: readSQLiteTextColumn(active, index: 3),
                    nestingDepth: depth, agentName: readSQLiteTextColumn(active, index: 5), clientSurface: scanRootSurface
                )
                rows.append(UsageCachedSummaryRow(metadata: meta, scanRootSurface: scanRootSurface,
                                                  appDataDir: readSQLiteTextColumn(active, index: 7), lastModifiedTime: readSQLiteTextColumn(active, index: 6)))
            }
            rows.sort { $0.metadata.conversationID < $1.metadata.conversationID }
            return .success(.success(rows: rows, fingerprint: fingerprint))
        }
        switch tx { case .success(let o): return o; case .failure(.busy): return .busy; case .failure(.error(let m)): return .unreadable(m) }
    }

    private static func readSQLiteTextColumn(_ stmt: OpaquePointer, index: Int32) -> String? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL, let ptr = sqlite3_column_text(stmt, index) else { return nil }
        let len = Int(sqlite3_column_bytes(stmt, index))
        return (len > 0 && len <= maxBlobSizeBytes) ? trimmedNonEmpty(String(cString: ptr)) : nil
    }

    internal static func parsePreferredWorkspaceURI(from raw: String?) -> String? {
        guard let trimmed = trimmedNonEmpty(raw) else { return nil }
        if trimmed.hasPrefix("[") {
            guard let data = trimmed.data(using: .utf8), let arr = try? JSONSerialization.jsonObject(with: data) as? [Any] else { return nil }
            var firstValid: String?
            for case let cand as String in arr {
                guard let clean = trimmedNonEmpty(cand) else { continue }
                let lower = clean.lowercased()
                guard lower.hasPrefix("file://") || clean.hasPrefix("/") else { continue }
                if firstValid == nil { firstValid = clean }
                if let norm = UsageAggregator.normalizeWorkspaceURI(clean), !norm.isTemporaryWorktree { return clean }
            }
            return firstValid
        }
        let lower = trimmed.lowercased()
        return (lower.hasPrefix("file://") || trimmed.hasPrefix("/")) ? trimmed : nil
    }

    private static func deduplicateConversationSummaries(_ rows: [UsageCachedSummaryRow], turns: [RawUsageTurn]) -> [String: UsageConversationMetadata] {
        guard !rows.isEmpty else { return [:] }
        var votes: [String: [UsageClientSurface: Int]] = [:]
        for t in turns { if let s = t.clientSurface, s != .unknown { votes[t.conversationID, default: [:]][s, default: 0] += 1 } }
        let turnSurfaceByConv = votes.compactMapValues { $0.min { $0.value != $1.value ? $0.value > $1.value : $0.key.rawValue < $1.key.rawValue }?.key }

        let grouped = Dictionary(grouping: rows, by: \.metadata.conversationID)
        var result: [String: UsageConversationMetadata] = [:]; result.reserveCapacity(grouped.count)
        for (convID, candidates) in grouped {
            let turnSurface = turnSurfaceByConv[convID]
            let ranked = candidates.sorted { shouldPreferSummaryRow($0, over: $1, turnSurface: turnSurface) }
            guard let winner = ranked.first else { continue }
            var title = winner.metadata.title, ws = winner.metadata.workspaceURI
            var wsIsWorktree = ws.flatMap { UsageAggregator.normalizeWorkspaceURI($0)?.isTemporaryWorktree } ?? false
            var parentID = winner.metadata.parentConversationID, depth = winner.metadata.nestingDepth, agent = winner.metadata.agentName
            for other in ranked.dropFirst() {
                if title == nil { title = other.metadata.title }
                if let candWS = other.metadata.workspaceURI {
                    let candWT = UsageAggregator.normalizeWorkspaceURI(candWS)?.isTemporaryWorktree ?? false
                    if ws == nil || (wsIsWorktree && !candWT) { ws = candWS; wsIsWorktree = candWT }
                }
                if parentID == nil, let candP = other.metadata.parentConversationID { parentID = candP; if depth == 0 { depth = other.metadata.nestingDepth } }
                if agent == nil { agent = other.metadata.agentName }
                if depth == 0 && other.metadata.nestingDepth > 0 { depth = other.metadata.nestingDepth }
            }
            let appDirSurface = UsageClientSurface.fromRootName(winner.appDataDir)
            let resolved: UsageClientSurface = if let turnSurface, turnSurface != .unknown { turnSurface }
                else if appDirSurface != .unknown { appDirSurface }
                else { winner.scanRootSurface }
            result[convID] = UsageConversationMetadata(conversationID: convID, title: title, workspaceURI: ws, parentConversationID: parentID,
                                                       nestingDepth: depth, agentName: agent, clientSurface: resolved)
        }
        return result
    }

    private static func summaryRowRichnessScore(_ row: UsageCachedSummaryRow) -> Int {
        var score = (row.metadata.title != nil ? 2 : 0) + (row.metadata.parentConversationID != nil ? 2 : 0) + (row.metadata.agentName != nil ? 1 : 0)
        if let ws = row.metadata.workspaceURI { score += (UsageAggregator.normalizeWorkspaceURI(ws)?.isTemporaryWorktree ?? false) ? 1 : 2 }
        return score
    }

    private static func shouldPreferSummaryRow(_ lhs: UsageCachedSummaryRow, over rhs: UsageCachedSummaryRow, turnSurface: UsageClientSurface?) -> Bool {
        if let turnSurface, turnSurface != .unknown {
            let lMatch = (lhs.scanRootSurface == turnSurface), rMatch = (rhs.scanRootSurface == turnSurface)
            if lMatch != rMatch { return lMatch }
        }
        let lRich = summaryRowRichnessScore(lhs), rRich = summaryRowRichnessScore(rhs)
        if lRich != rRich { return lRich > rRich }
        let lNat = (UsageClientSurface.fromRootName(lhs.appDataDir) == lhs.scanRootSurface), rNat = (UsageClientSurface.fromRootName(rhs.appDataDir) == rhs.scanRootSurface)
        if lNat != rNat { return lNat }
        switch (lhs.lastModifiedTime, rhs.lastModifiedTime) {
        case (.some(let l), .some(let r)) where l != r: return l > r
        case (.some, .none): return true
        case (.none, .some): return false
        default: return lhs.scanRootSurface.rawValue < rhs.scanRootSurface.rawValue
        }
    }

    // MARK: - Path B: JSONL 64 KiB Append-Only Streaming Pre-Filter

    private struct TranscriptIncrementalContext: Sendable {
        let cachedTurns: [RawUsageTurn], expectedInode: UInt64, startOffset: Int64, initialInheritedModel: String?, previousPrunedByDBConvID: String?
    }
    private enum TranscriptReadOutcome: Sendable {
        case success(turns: [RawUsageTurn], fingerprint: UsageTranscriptFingerprint, parsedByteOffset: Int64, lastInheritedModel: String?, usedIncremental: Bool)
        case skipped(String)
    }

    private static func appendLineSlice(_ slice: ArraySlice<UInt8>, to lineBuffer: inout [UInt8], discarding: inout Bool) {
        guard !discarding, !slice.isEmpty else { return }
        if lineBuffer.count + slice.count <= Self.maxJSONLLineBytes { lineBuffer.append(contentsOf: slice) }
        else { discarding = true; lineBuffer.removeAll(keepingCapacity: false) }
    }

    private static func readTranscriptTurnsStreaming(
        at url: URL, conversationID: String, clientSurface: UsageClientSurface, incremental: TranscriptIncrementalContext?
    ) -> TranscriptReadOutcome {
        do { try AtomicFileStore.rejectIfSymlink(at: url) } catch { return .skipped(error.localizedDescription) }
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { let err = errno; return .skipped(err == ELOOP ? "Refused symlink (ELOOP)" : "open failed (errno=\(err))") }
        defer { _ = close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0 else { return .skipped("fstat failed (errno=\(errno))") }
        guard (st.st_mode & S_IFMT) == S_IFREG else { return .skipped("Refused non-regular file") }
        let statSnap = SQLiteSupport.makeStatSnapshot(st)
        guard statSnap.size <= Self.maxTranscriptBudgetBytes else { return .skipped("Transcript exceeds 256 MiB budget (\(statSnap.size) bytes)") }

        let fingerprint = UsageTranscriptFingerprint(inode: statSnap.inode, mtimeNs: statSnap.mtimeNs, size: statSnap.size)
        var usedIncremental = false, effectiveStartOffset: Int64 = 0, effectiveInitialModel: String?, cachedTurnsForMerge: [RawUsageTurn] = []
        if let inc = incremental, inc.startOffset > 0, statSnap.inode == inc.expectedInode, statSnap.size >= inc.startOffset {
            if lseek(fd, off_t(inc.startOffset), SEEK_SET) == off_t(inc.startOffset) {
                usedIncremental = true; effectiveStartOffset = inc.startOffset
                effectiveInitialModel = inc.initialInheritedModel; cachedTurnsForMerge = inc.cachedTurns
            } else { _ = lseek(fd, 0, SEEK_SET) }
        }

        var chunk = [UInt8](repeating: 0, count: Self.streamingChunkSize)
        var lineBuffer: [UInt8] = []; lineBuffer.reserveCapacity(8 * 1024)
        var discarding = false
        var turnsByStep: [Int: RawUsageTurn] = [:]
        var allSettingsModels: [(stepIndex: Int, model: String)] = [], committedSettingsModels: [(stepIndex: Int, model: String)] = []
        let decoder = JSONDecoder()

        func flushLine(isCommittedNewline: Bool) {
            defer { lineBuffer.removeAll(keepingCapacity: true); discarding = false }
            guard !discarding, !lineBuffer.isEmpty else { return }
            if lineBuffer.last == 0x0D { lineBuffer.removeLast() }
            guard !lineBuffer.isEmpty else { return }
            let isPlannerDone = containsByteSubsequence(lineBuffer, needle: plannerResponseBytes) && containsByteSubsequence(lineBuffer, needle: doneBytes)
            let isModelSwitch = !isPlannerDone && containsByteSubsequence(lineBuffer, needle: userInputBytes) && containsByteSubsequence(lineBuffer, needle: modelSelectionBytes)
            guard (isPlannerDone || isModelSwitch),
                  let dto = try? decoder.decode(TranscriptLineDTO.self, from: Data(lineBuffer)),
                  let stepIndex = dto.stepIndex, stepIndex >= 0 else { return }

            if dto.type == "USER_INPUT" {
                if let content = dto.content, let selected = extractModelFromSettingsChange(content) {
                    allSettingsModels.append((stepIndex, selected))
                    if isCommittedNewline { committedSettingsModels.append((stepIndex, selected)) }
                }
                return
            }
            guard dto.type == "PLANNER_RESPONSE", dto.status == "DONE" else { return }
            let turn = RawUsageTurn(
                conversationID: conversationID, stepIndex: stepIndex, timestamp: dto.parsedTimestamp,
                rawModelID: trimmedNonEmpty(dto.model) ?? "unknown", displayLabel: nil,
                inputTokens: dto.inputTokens ?? 0, outputTokens: dto.outputTokens ?? 0, thinkingTokens: dto.thinkingTokens,
                cacheReadTokens: dto.cacheReadTokens ?? 0, cacheWriteTokens: dto.cacheWriteTokens ?? dto.cacheCreationTokens ?? 0,
                cacheWrite1hTokens: dto.cacheWrite1hTokens ?? 0, ttftMs: nil, streamingMs: nil,
                hasNativeTiming: false, hasExplicitCacheFields: dto.hasExplicitCacheFields,
                source: .transcriptJSONL, responseID: nil, clientSurface: clientSurface
            )
            if !turn.isEmptyUsage { turnsByStep[stepIndex] = turn }
        }

        var currentOffset = effectiveStartOffset, lastNewlineEndOffset = effectiveStartOffset
        while true {
            let bytesRead = read(fd, &chunk, chunk.count)
            if bytesRead < 0 { if errno == EINTR { continue }; return .skipped("read failed (errno=\(errno))") }
            if bytesRead == 0 { break }
            var sliceStart = 0
            for idx in 0..<bytesRead where chunk[idx] == 0x0A {
                appendLineSlice(chunk[sliceStart..<idx], to: &lineBuffer, discarding: &discarding)
                flushLine(isCommittedNewline: true)
                lastNewlineEndOffset = currentOffset + Int64(idx + 1)
                sliceStart = idx + 1
            }
            appendLineSlice(chunk[sliceStart..<bytesRead], to: &lineBuffer, discarding: &discarding)
            currentOffset += Int64(bytesRead)
        }
        if !lineBuffer.isEmpty { flushLine(isCommittedNewline: false) }

        committedSettingsModels.sort { $0.stepIndex < $1.stepIndex }
        let newLastInheritedModel = committedSettingsModels.last?.model ?? effectiveInitialModel
        let sortedSteps = turnsByStep.keys.sorted()
        var deltaTurns: [RawUsageTurn] = []; deltaTurns.reserveCapacity(sortedSteps.count)
        if allSettingsModels.isEmpty && effectiveInitialModel == nil {
            for step in sortedSteps { if let turn = turnsByStep[step] { deltaTurns.append(turn) } }
        } else {
            allSettingsModels.sort { $0.stepIndex < $1.stepIndex }
            var switchIdx = 0, activeModel = effectiveInitialModel
            for step in sortedSteps {
                while switchIdx < allSettingsModels.count && allSettingsModels[switchIdx].stepIndex <= step {
                    activeModel = allSettingsModels[switchIdx].model; switchIdx += 1
                }
                guard let turn = turnsByStep[step] else { continue }
                if turn.rawModelID == "unknown", let inherited = activeModel {
                    deltaTurns.append(RawUsageTurn(
                        conversationID: turn.conversationID, stepIndex: turn.stepIndex, timestamp: turn.timestamp,
                        rawModelID: inherited, displayLabel: inherited, inputTokens: turn.inputTokens, outputTokens: turn.outputTokens,
                        thinkingTokens: turn.thinkingTokens, cacheReadTokens: turn.cacheReadTokens, cacheWriteTokens: turn.cacheWriteTokens,
                        cacheWrite1hTokens: turn.cacheWrite1hTokens, ttftMs: turn.ttftMs, streamingMs: turn.streamingMs,
                        hasNativeTiming: turn.hasNativeTiming, hasExplicitCacheFields: turn.hasExplicitCacheFields,
                        source: turn.source, responseID: turn.responseID, generationIndex: turn.generationIndex, clientSurface: turn.clientSurface
                    ))
                } else { deltaTurns.append(turn) }
            }
        }

        let finalTurns = usedIncremental ? mergeTurnsByStep(cachedTurnsForMerge, overridingWith: deltaTurns) : deltaTurns
        return .success(turns: finalTurns, fingerprint: fingerprint, parsedByteOffset: lastNewlineEndOffset,
                        lastInheritedModel: newLastInheritedModel, usedIncremental: usedIncremental)
    }

    internal static func extractModelFromSettingsChange(_ content: String) -> String? {
        guard let markerRange = content.range(of: "Model Selection"),
              let toRange = content[markerRange.lowerBound...].range(of: " to ") else { return nil }
        let tail = content[toRange.upperBound...]
        let endIdx = [tail.range(of: ". ")?.lowerBound, tail.firstIndex(of: "\n"), tail.firstIndex(of: "`")].compactMap { $0 }.min() ?? tail.endIndex
        let candidate = tail[..<endIdx].trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: ".")).trimmingCharacters(in: .whitespacesAndNewlines)
        return (!candidate.isEmpty && candidate.lowercased() != "none") ? candidate : nil
    }

    private static func containsByteSubsequence(_ haystack: [UInt8], needle: [UInt8]) -> Bool {
        guard !needle.isEmpty, haystack.count >= needle.count else { return false }
        let first = needle[0]
        for i in 0...(haystack.count - needle.count) where haystack[i] == first {
            if haystack[i..<(i + needle.count)].elementsEqual(needle) { return true }
        }
        return false
    }

    private struct TranscriptLineDTO: Decodable {
        let type: String?, status: String?, stepIndex: Int?, parsedTimestamp: Date?, model: String?, content: String?
        let inputTokens: Int64?, outputTokens: Int64?, cacheReadTokens: Int64?
        let cacheWriteTokens: Int64?, cacheCreationTokens: Int64?, cacheWrite1hTokens: Int64?, thinkingTokens: Int64?
        let hasExplicitCacheFields: Bool

        private enum CodingKeys: String, CodingKey {
            case type, status, model, content, stepIndex = "step_index", createdAt = "created_at"
            case inputTokens = "input_tokens", outputTokens = "output_tokens", cacheReadTokens = "cache_read_tokens"
            case cacheWriteTokens = "cache_write_tokens", cacheCreationTokens = "cache_creation_tokens"
            case cacheWrite1hTokens = "cache_write_1h_tokens", thinkingTokens = "thinking_tokens"
        }

        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            type = try c.decodeIfPresent(String.self, forKey: .type); status = try c.decodeIfPresent(String.self, forKey: .status)
            stepIndex = try c.decodeIfPresent(Int.self, forKey: .stepIndex); model = try c.decodeIfPresent(String.self, forKey: .model)
            content = try c.decodeIfPresent(String.self, forKey: .content)
            inputTokens = try c.decodeIfPresent(Int64.self, forKey: .inputTokens); outputTokens = try c.decodeIfPresent(Int64.self, forKey: .outputTokens)
            cacheReadTokens = try c.decodeIfPresent(Int64.self, forKey: .cacheReadTokens); cacheWriteTokens = try c.decodeIfPresent(Int64.self, forKey: .cacheWriteTokens)
            cacheCreationTokens = try c.decodeIfPresent(Int64.self, forKey: .cacheCreationTokens)
            cacheWrite1hTokens = try c.decodeIfPresent(Int64.self, forKey: .cacheWrite1hTokens); thinkingTokens = try c.decodeIfPresent(Int64.self, forKey: .thinkingTokens)
            hasExplicitCacheFields = cacheReadTokens != nil || cacheWriteTokens != nil || cacheCreationTokens != nil || cacheWrite1hTokens != nil

            if let s = try? c.decodeIfPresent(String.self, forKey: .createdAt) { parsedTimestamp = AntigravityUsageCollector.parseISO8601Date(s) }
            else if let n = try? c.decodeIfPresent(Double.self, forKey: .createdAt) {
                parsedTimestamp = Date(timeIntervalSince1970: n > 1_000_000_000_000 ? (n / 1_000.0) : n)
            } else { parsedTimestamp = nil }
        }
    }

    private static func parseISO8601Date(_ raw: String) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return (try? iso8601FractionalStyle.parse(trimmed)) ?? (try? iso8601WholeStyle.parse(trimmed))
    }

    private static func trimmedNonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }

    // MARK: - Incremental Price-Free SQLite WAL Disk Cache (`usage-cache.sqlite`)

    private func loadCacheIfNeeded() throws -> UsageCacheSnapshot {
        if let cached = inMemoryCache { return cached }
        guard let cacheURL = cacheFileURL else {
            let empty = UsageCacheSnapshot.empty(schemaVersion: Self.cacheSchemaVersion); inMemoryCache = empty; return empty
        }
        let store = cacheStore ?? {
            let s = UsageSQLiteCacheStore(fileURL: cacheURL, expectedSchemaVersion: Self.cacheSchemaVersion)
            cacheStore = s; return s
        }()
        let snapshot = try store.loadSnapshot()
        inMemoryCache = snapshot
        for (key, entry) in snapshot.databases {
            if let idxSum = entry.cursorIdxSum, let metaSum = entry.cursorMetaBytesSum {
                inMemoryCursorSignatures[key] = DatabaseCursorSignature(idxSum: idxSum, metadataBytesSum: metaSum)
            }
        }
        return snapshot
    }
}

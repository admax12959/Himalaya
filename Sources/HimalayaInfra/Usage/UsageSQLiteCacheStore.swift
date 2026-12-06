internal import Foundation
internal import HimalayaCore
internal import Darwin
internal import os
internal import SQLite3

// MARK: - Cache Model Types

internal struct UsageDatabaseFingerprint: Codable, Equatable, Hashable, Sendable {
    let dbInode: UInt64
    let dbMtimeNs: Int64
    let dbSize: Int64
    let walMtimeNs: Int64?
    let walSize: Int64?
}

internal struct UsageTranscriptFingerprint: Codable, Equatable, Hashable, Sendable {
    let inode: UInt64
    let mtimeNs: Int64
    let size: Int64
}

internal struct UsageCachedDatabaseEntry: Codable, Equatable, Sendable {
    let fingerprint: UsageDatabaseFingerprint
    let turns: [RawUsageTurn]
    let maxStepIndex: Int?
    let completedStepCount: Int?
    let isForeign: Bool
}

internal struct UsageCachedTranscriptEntry: Codable, Equatable, Sendable {
    let fingerprint: UsageTranscriptFingerprint
    let turns: [RawUsageTurn]
    let parsedByteOffset: Int64
    let lastInheritedModel: String?
    let prunedByDBConversationID: String?
}

internal struct UsageCachedSummaryRow: Codable, Equatable, Sendable {
    let metadata: UsageConversationMetadata
    let scanRootSurface: UsageClientSurface
    let appDataDir: String?
    let lastModifiedTime: String?
}

internal struct UsageCachedSummaryDBEntry: Codable, Equatable, Sendable {
    let fingerprint: UsageDatabaseFingerprint
    let rows: [UsageCachedSummaryRow]
}

internal struct UsageCacheSnapshot: Equatable, Sendable {
    let schemaVersion: Int
    var databases: [String: UsageCachedDatabaseEntry]
    var transcripts: [String: UsageCachedTranscriptEntry]
    var conversationSummaries: [String: UsageCachedSummaryDBEntry]

    static func empty(schemaVersion: Int) -> UsageCacheSnapshot {
        UsageCacheSnapshot(
            schemaVersion: schemaVersion,
            databases: [:],
            transcripts: [:],
            conversationSummaries: [:]
        )
    }
}

internal struct UsageCacheDelta: Sendable {
    var upsertedDatabases: [String: UsageCachedDatabaseEntry] = [:]
    var deletedDatabaseKeys: [String] = []
    var upsertedTranscripts: [String: UsageCachedTranscriptEntry] = [:]
    var deletedTranscriptKeys: [String] = []
    var upsertedSummaries: [String: UsageCachedSummaryDBEntry] = [:]
    var deletedSummaryKeys: [String] = []

    var isEmpty: Bool {
        upsertedDatabases.isEmpty
            && deletedDatabaseKeys.isEmpty
            && upsertedTranscripts.isEmpty
            && deletedTranscriptKeys.isEmpty
            && upsertedSummaries.isEmpty
            && deletedSummaryKeys.isEmpty
    }
}

// MARK: - Incremental SQLite WAL Cache Store

/// ACID, incremental SQLite WAL disk cache for price-free Antigravity usage telemetry.
///
/// Replaces full-file JSON rewrites with per-row SQLite upserts/deletes inside a single
/// `BEGIN IMMEDIATE ... COMMIT` transaction, while preserving symlink/non-regular file
/// rejection, `0o600` permissions, graceful disk-write degradation, and seamless migration
/// from legacy JSON or outdated schemas.
internal final class UsageSQLiteCacheStore: @unchecked Sendable {
    private static let logger = Logger(subsystem: "dev.himalaya.infra", category: "UsageSQLiteCacheStore")
    private static let sqliteMagicBytes: [UInt8] = Array("SQLite format 3\0".utf8)
    private static let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private static let cachePermissions: mode_t = 0o600
    private static let schemaVersionMetaKey = "schema_version"

    private static let walPragmasSQL = """
        PRAGMA journal_mode = WAL;
        PRAGMA synchronous = NORMAL;
        PRAGMA busy_timeout = 2000;
        PRAGMA temp_store = MEMORY;
        """

    private static let createSchemaSQL = """
        CREATE TABLE IF NOT EXISTS cache_meta (
            key TEXT PRIMARY KEY,
            value TEXT NOT NULL
        );
        CREATE TABLE IF NOT EXISTS db_entries (
            path_key TEXT PRIMARY KEY,
            db_inode INTEGER NOT NULL,
            db_mtime_ns INTEGER NOT NULL,
            db_size INTEGER NOT NULL,
            wal_mtime_ns INTEGER,
            wal_size INTEGER,
            max_step_index INTEGER,
            completed_step_count INTEGER,
            is_foreign INTEGER NOT NULL,
            turns_blob BLOB NOT NULL
        );
        CREATE TABLE IF NOT EXISTS transcript_entries (
            path_key TEXT PRIMARY KEY,
            inode INTEGER NOT NULL,
            mtime_ns INTEGER NOT NULL,
            size INTEGER NOT NULL,
            parsed_byte_offset INTEGER NOT NULL,
            last_inherited_model TEXT,
            pruned_by_db_conv_id TEXT,
            turns_blob BLOB NOT NULL
        );
        CREATE TABLE IF NOT EXISTS summary_entries (
            path_key TEXT PRIMARY KEY,
            db_inode INTEGER NOT NULL,
            db_mtime_ns INTEGER NOT NULL,
            db_size INTEGER NOT NULL,
            wal_mtime_ns INTEGER,
            wal_size INTEGER,
            rows_blob BLOB NOT NULL
        );
        """

    private static let upsertMetaSQL = """
        INSERT INTO cache_meta (key, value) VALUES (?, ?)
        ON CONFLICT(key) DO UPDATE SET
            value = excluded.value;
        """

    private static let upsertDBEntrySQL = """
        INSERT INTO db_entries (
            path_key, db_inode, db_mtime_ns, db_size, wal_mtime_ns, wal_size,
            max_step_index, completed_step_count, is_foreign, turns_blob
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(path_key) DO UPDATE SET
            db_inode = excluded.db_inode,
            db_mtime_ns = excluded.db_mtime_ns,
            db_size = excluded.db_size,
            wal_mtime_ns = excluded.wal_mtime_ns,
            wal_size = excluded.wal_size,
            max_step_index = excluded.max_step_index,
            completed_step_count = excluded.completed_step_count,
            is_foreign = excluded.is_foreign,
            turns_blob = excluded.turns_blob;
        """

    private static let deleteDBEntrySQL = """
        DELETE FROM db_entries WHERE path_key = ?;
        """

    private static let upsertTranscriptEntrySQL = """
        INSERT INTO transcript_entries (
            path_key, inode, mtime_ns, size, parsed_byte_offset,
            last_inherited_model, pruned_by_db_conv_id, turns_blob
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(path_key) DO UPDATE SET
            inode = excluded.inode,
            mtime_ns = excluded.mtime_ns,
            size = excluded.size,
            parsed_byte_offset = excluded.parsed_byte_offset,
            last_inherited_model = excluded.last_inherited_model,
            pruned_by_db_conv_id = excluded.pruned_by_db_conv_id,
            turns_blob = excluded.turns_blob;
        """

    private static let deleteTranscriptEntrySQL = """
        DELETE FROM transcript_entries WHERE path_key = ?;
        """

    private static let upsertSummaryEntrySQL = """
        INSERT INTO summary_entries (
            path_key, db_inode, db_mtime_ns, db_size, wal_mtime_ns, wal_size, rows_blob
        ) VALUES (?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(path_key) DO UPDATE SET
            db_inode = excluded.db_inode,
            db_mtime_ns = excluded.db_mtime_ns,
            db_size = excluded.db_size,
            wal_mtime_ns = excluded.wal_mtime_ns,
            wal_size = excluded.wal_size,
            rows_blob = excluded.rows_blob;
        """

    private static let deleteSummaryEntrySQL = """
        DELETE FROM summary_entries WHERE path_key = ?;
        """

    private static let selectSchemaVersionSQL = """
        SELECT value FROM cache_meta WHERE key = 'schema_version';
        """

    private static let selectDBEntriesSQL = """
        SELECT path_key, db_inode, db_mtime_ns, db_size, wal_mtime_ns, wal_size,
               max_step_index, completed_step_count, is_foreign, turns_blob
        FROM db_entries;
        """

    private static let selectTranscriptEntriesSQL = """
        SELECT path_key, inode, mtime_ns, size, parsed_byte_offset,
               last_inherited_model, pruned_by_db_conv_id, turns_blob
        FROM transcript_entries;
        """

    private static let selectSummaryEntriesSQL = """
        SELECT path_key, db_inode, db_mtime_ns, db_size, wal_mtime_ns, wal_size, rows_blob
        FROM summary_entries;
        """

    private enum InternalError: Error {
        case sqlite(code: Int32, message: String)
        case corruptData(String)
        case io(code: Int32, detail: String)

        var isCorruption: Bool {
            switch self {
            case .sqlite(let code, _):
                return code == SQLITE_CORRUPT || code == SQLITE_NOTADB
            case .corruptData:
                return true
            case .io:
                return false
            }
        }
    }

    private enum ReadValidationOutcome {
        case missing
        case present(walOrShmPresent: Bool)
        case unreadableIO(Int32, String)
    }

    private enum WriteValidationOutcome {
        case ready(primaryExists: Bool, primaryInode: UInt64?)
        case unwritable(Int32, String)
    }

    private enum HeaderProbeOutcome {
        case sqlite3(inode: UInt64)
        case nonSQLite
        case missing
        case ioError(Int32)
    }

    let fileURL: URL
    let expectedSchemaVersion: Int

    private let standardizedURL: URL
    private let walURL: URL
    private let shmURL: URL
    private let journalURL: URL

    private let lock = NSLock()
    private var db: OpaquePointer?
    private var openedFileInode: UInt64?
    private var needsRebuild: Bool = false

    init(fileURL: URL, expectedSchemaVersion: Int) {
        self.fileURL = fileURL
        self.expectedSchemaVersion = expectedSchemaVersion
        let std = fileURL.standardizedFileURL
        self.standardizedURL = std
        self.walURL = URL(fileURLWithPath: std.path + "-wal", isDirectory: false)
        self.shmURL = URL(fileURLWithPath: std.path + "-shm", isDirectory: false)
        self.journalURL = URL(fileURLWithPath: std.path + "-journal", isDirectory: false)
    }

    deinit {
        if let handle = db {
            _ = sqlite3_close_v2(handle)
            db = nil
        }
    }

    /// Loads the complete cached snapshot from disk.
    ///
    /// - Returns an empty snapshot without creating the file when missing.
    /// - Returns an empty snapshot and marks the store for rebuild on legacy JSON,
    ///   corrupted SQLite databases, or schema version mismatch.
    /// - Throws `AntigravityUsageCollectorError.storageCorrupted` on symlink/non-regular file tampering.
    /// - Throws `AntigravityUsageCollectorError.permissionDenied` on `EACCES`/`EPERM`.
    func loadSnapshot() throws -> UsageCacheSnapshot {
        try lock.withLock {
            try loadSnapshotLocked()
        }
    }

    /// Incrementally applies `delta` inside a single atomic `BEGIN IMMEDIATE ... COMMIT` transaction,
    /// or atomically rebuilds the SQLite WAL cache from `fullSnapshotIfRebuilding()` when migrating
    /// from legacy JSON, recovering from corruption, or upgrading schema versions.
    ///
    /// - Throws `AntigravityUsageCollectorError.storageCorrupted` on symlink/non-regular file tampering.
    /// - Logs and returns gracefully without throwing on ordinary disk write failures.
    func applyDelta(
        _ delta: UsageCacheDelta,
        fullSnapshotIfRebuilding: () -> UsageCacheSnapshot
    ) throws {
        try lock.withLock {
            try applyDeltaLocked(delta, fullSnapshotIfRebuilding: fullSnapshotIfRebuilding)
        }
    }

    /// Whether the store detected a legacy JSON, corrupted DB, outdated schema, or prior
    /// persistence failure that requires rebuilding on the next `applyDelta` call (even if empty).
    var hasPendingRebuild: Bool {
        lock.withLock {
            needsRebuild
        }
    }

    /// Closes any open SQLite handle owned by this store.
    func close() {
        lock.withLock {
            closeLocked()
        }
    }

    // MARK: - Locked Implementation

    private func closeLocked() {
        if let handle = db {
            _ = sqlite3_close_v2(handle)
            db = nil
        }
    }

    private func loadSnapshotLocked() throws -> UsageCacheSnapshot {
        let validation = try validatePathsForRead()
        let walOrShmPresent: Bool
        switch validation {
        case .missing:
            closeLocked()
            openedFileInode = nil
            needsRebuild = false
            return .empty(schemaVersion: expectedSchemaVersion)
        case .unreadableIO(let code, let path):
            Self.logger.warning(
                "Failed inspecting usage cache at \(path, privacy: .private) (errno \(code, privacy: .public)); scheduling rebuild"
            )
            closeLocked()
            needsRebuild = true
            return .empty(schemaVersion: expectedSchemaVersion)
        case .present(let hasSidecars):
            walOrShmPresent = hasSidecars
        }

        let fileInode: UInt64
        switch try probeSQLiteHeader(forRead: true) {
        case .missing:
            closeLocked()
            openedFileInode = nil
            needsRebuild = false
            return .empty(schemaVersion: expectedSchemaVersion)
        case .nonSQLite:
            Self.logger.info(
                "Usage cache at \(self.standardizedURL.path, privacy: .private) is not SQLite 3 (legacy JSON or truncated); scheduling rebuild"
            )
            closeLocked()
            needsRebuild = true
            return .empty(schemaVersion: expectedSchemaVersion)
        case .ioError(let code):
            Self.logger.warning(
                "Failed probing usage cache header at \(self.standardizedURL.path, privacy: .private) (errno \(code, privacy: .public)); scheduling rebuild"
            )
            closeLocked()
            needsRebuild = true
            return .empty(schemaVersion: expectedSchemaVersion)
        case .sqlite3(let inode):
            fileInode = inode
        }

        // Open a dedicated read-only connection so loadSnapshot never mutates or creates files.
        do {
            let snapshot = try openAndReadSnapshot(immutable: false)
            if !walOrShmPresent {
                enforcePermissions0600BestEffort(paths: [shmURL.path])
            }
            needsRebuild = false
            openedFileInode = fileInode
            return snapshot
        } catch let err as InternalError {
            if !walOrShmPresent, case .sqlite(let code, _) = err,
               code == SQLITE_CANTOPEN || code == SQLITE_READONLY {
                // Retry immutable read-only when a WAL-mode DB sits in a read-only directory without -wal/-shm.
                do {
                    let snapshot = try openAndReadSnapshot(immutable: true)
                    needsRebuild = false
                    openedFileInode = fileInode
                    return snapshot
                } catch {
                    Self.logger.warning(
                        "Usage cache immutable read fallback failed at \(self.standardizedURL.path, privacy: .private): \(error.localizedDescription, privacy: .public); scheduling rebuild"
                    )
                }
            } else {
                Self.logger.warning(
                    "Usage cache read/validation failed at \(self.standardizedURL.path, privacy: .private): \(String(describing: err), privacy: .public); scheduling rebuild"
                )
            }
            closeLocked()
            needsRebuild = true
            return .empty(schemaVersion: expectedSchemaVersion)
        } catch {
            Self.logger.warning(
                "Unexpected error reading usage cache at \(self.standardizedURL.path, privacy: .private): \(error.localizedDescription, privacy: .public); scheduling rebuild"
            )
            closeLocked()
            needsRebuild = true
            return .empty(schemaVersion: expectedSchemaVersion)
        }
    }

    private func openAndReadSnapshot(immutable: Bool) throws -> UsageCacheSnapshot {
        var readHandle: OpaquePointer?
        let openRC: Int32
        if immutable {
            let uri = Self.makeImmutableReadOnlyURI(forPath: standardizedURL.path)
            openRC = sqlite3_open_v2(uri, &readHandle, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil)
        } else {
            openRC = sqlite3_open_v2(standardizedURL.path, &readHandle, SQLITE_OPEN_READONLY, nil)
        }
        guard openRC == SQLITE_OK, let handle = readHandle else {
            let detail = readHandle.flatMap { sqlite3_errmsg($0) }.map { String(cString: $0) }
                ?? "sqlite3_open_v2(\(openRC))"
            if let h = readHandle {
                _ = sqlite3_close_v2(h)
            }
            throw InternalError.sqlite(code: openRC, message: detail)
        }
        defer { _ = sqlite3_close_v2(handle) }

        _ = sqlite3_busy_timeout(handle, 2000)
        return try readSnapshot(from: handle)
    }

    private func applyDeltaLocked(
        _ delta: UsageCacheDelta,
        fullSnapshotIfRebuilding: () -> UsageCacheSnapshot
    ) throws {
        // Always enforce symlink/non-regular file security checks even when delta is empty.
        let validation = try validatePathsForWrite()
        let primaryExists: Bool
        let primaryInode: UInt64?
        switch validation {
        case .unwritable(let code, let path):
            Self.logger.error(
                "Cannot write usage cache at \(path, privacy: .private) (errno \(code, privacy: .public)); preserving in-memory telemetry"
            )
            needsRebuild = true
            return
        case .ready(let exists, let inode):
            primaryExists = exists
            primaryInode = inode
        }

        if delta.isEmpty && !needsRebuild {
            return
        }

        if needsRebuild {
            let snapshot = fullSnapshotIfRebuilding()
            try rebuildDatabaseLocked(baseSnapshot: snapshot, delta: delta)
            return
        }

        if !primaryExists {
            closeLocked()
            if openedFileInode != nil {
                // Previously loaded/created cache disappeared externally: restore full snapshot.
                let snapshot = fullSnapshotIfRebuilding()
                try rebuildDatabaseLocked(baseSnapshot: snapshot, delta: delta)
            } else {
                // Brand-new cache file: create atomically with delta entries.
                try rebuildDatabaseLocked(baseSnapshot: nil, delta: delta)
            }
            return
        }

        if let expectedInode = openedFileInode, let currentInode = primaryInode, expectedInode != currentInode {
            // File on disk was replaced externally: rebuild cleanly.
            closeLocked()
            let snapshot = fullSnapshotIfRebuilding()
            try rebuildDatabaseLocked(baseSnapshot: snapshot, delta: delta)
            return
        }

        if db == nil {
            switch try probeSQLiteHeader(forRead: false) {
            case .sqlite3(let inode):
                do {
                    let handle = try openExistingReadWriteDatabase()
                    if try !verifySchemaMatches(on: handle) {
                        _ = sqlite3_close_v2(handle)
                        let snapshot = fullSnapshotIfRebuilding()
                        try rebuildDatabaseLocked(baseSnapshot: snapshot, delta: delta)
                        return
                    }
                    db = handle
                    openedFileInode = inode
                } catch let err as InternalError where err.isCorruption {
                    Self.logger.warning(
                        "Existing usage cache at \(self.standardizedURL.path, privacy: .private) is corrupted; rebuilding"
                    )
                    let snapshot = fullSnapshotIfRebuilding()
                    try rebuildDatabaseLocked(baseSnapshot: snapshot, delta: delta)
                    return
                } catch {
                    Self.logger.error(
                        "Failed opening usage cache for write at \(self.standardizedURL.path, privacy: .private): \(error.localizedDescription, privacy: .public); preserving in-memory telemetry"
                    )
                    needsRebuild = true
                    return
                }
            case .nonSQLite:
                let snapshot = fullSnapshotIfRebuilding()
                try rebuildDatabaseLocked(baseSnapshot: snapshot, delta: delta)
                return
            case .missing:
                let snapshot = openedFileInode != nil ? fullSnapshotIfRebuilding() : nil
                try rebuildDatabaseLocked(baseSnapshot: snapshot, delta: delta)
                return
            case .ioError(let code):
                Self.logger.error(
                    "Failed probing usage cache before write at \(self.standardizedURL.path, privacy: .private) (errno \(code, privacy: .public)); preserving in-memory telemetry"
                )
                needsRebuild = true
                return
            }
        }

        guard let handle = db else {
            needsRebuild = true
            return
        }

        do {
            try applyDeltaTransaction(on: handle, delta: delta)
            enforcePermissions0600BestEffort()
        } catch let err as InternalError where err.isCorruption {
            Self.logger.warning(
                "SQLite corruption detected during incremental cache update at \(self.standardizedURL.path, privacy: .private); rebuilding"
            )
            closeLocked()
            let snapshot = fullSnapshotIfRebuilding()
            try rebuildDatabaseLocked(baseSnapshot: snapshot, delta: delta)
        } catch {
            Self.logger.error(
                "Failed committing incremental usage cache delta at \(self.standardizedURL.path, privacy: .private): \(error.localizedDescription, privacy: .public); preserving in-memory telemetry"
            )
            closeLocked()
            needsRebuild = true
        }
    }

    // MARK: - Atomic Rebuild / Initial Creation

    private func rebuildDatabaseLocked(
        baseSnapshot: UsageCacheSnapshot?,
        delta: UsageCacheDelta
    ) throws {
        // Re-check symlink safety before touching the filesystem.
        try rejectAncestorSymlinks()

        let parentDir = standardizedURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(
                at: parentDir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            Self.logger.error(
                "Failed creating usage cache directory \(parentDir.path, privacy: .private): \(error.localizedDescription, privacy: .public); preserving in-memory telemetry"
            )
            needsRebuild = true
            return
        }

        // Re-verify parent directory and target paths after directory creation.
        try rejectSymlink(at: parentDir)
        switch try validatePathsForWrite() {
        case .unwritable(let code, let path):
            Self.logger.error(
                "Usage cache path unwritable at \(path, privacy: .private) (errno \(code, privacy: .public)); preserving in-memory telemetry"
            )
            needsRebuild = true
            return
        case .ready:
            break
        }

        let merged = Self.merge(baseSnapshot: baseSnapshot, delta: delta, schemaVersion: expectedSchemaVersion)

        let tempName = ".\(standardizedURL.lastPathComponent).rebuild.\(UUID().uuidString)"
        let tempURL = parentDir.appendingPathComponent(tempName, isDirectory: false)
        let tempWalPath = tempURL.path + "-wal"
        let tempShmPath = tempURL.path + "-shm"
        let tempJournalPath = tempURL.path + "-journal"

        // Atomically create temp file with 0o600 permissions before SQLite opens it.
        let tempFD = open(tempURL.path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW, Self.cachePermissions)
        guard tempFD >= 0 else {
            let err = errno
            Self.logger.error(
                "Failed creating temporary usage cache file at \(tempURL.path, privacy: .private) (errno \(err, privacy: .public)); preserving in-memory telemetry"
            )
            needsRebuild = true
            return
        }
        _ = fchmod(tempFD, Self.cachePermissions)
        _ = Darwin.close(tempFD)

        var renamed = false
        defer {
            if !renamed {
                _ = unlink(tempURL.path)
            }
            _ = unlink(tempWalPath)
            _ = unlink(tempShmPath)
            _ = unlink(tempJournalPath)
        }

        do {
            var tempHandle: OpaquePointer?
            let openRC = sqlite3_open_v2(tempURL.path, &tempHandle, SQLITE_OPEN_READWRITE, nil)
            guard openRC == SQLITE_OK, let handle = tempHandle else {
                let message = tempHandle.flatMap { sqlite3_errmsg($0) }.map { String(cString: $0) }
                    ?? "sqlite3_open_v2(\(openRC))"
                if let h = tempHandle {
                    _ = sqlite3_close_v2(h)
                }
                throw InternalError.sqlite(code: openRC, message: message)
            }

            var closed = false
            defer {
                if !closed {
                    _ = sqlite3_close_v2(handle)
                }
            }

            try executeSQL(Self.walPragmasSQL, on: handle)
            try executeSQL(Self.createSchemaSQL, on: handle)
            try populateFullSnapshotTransaction(on: handle, snapshot: merged)
            try executeSQL("PRAGMA wal_checkpoint(TRUNCATE);", on: handle)

            let closeRC = sqlite3_close_v2(handle)
            closed = true
            if closeRC != SQLITE_OK {
                throw InternalError.sqlite(code: closeRC, message: "sqlite3_close_v2(\(closeRC))")
            }

            // Ensure 0o600 and fsync durability before atomic swap.
            let syncFD = open(tempURL.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
            if syncFD >= 0 {
                _ = fchmod(syncFD, Self.cachePermissions)
                if fsync(syncFD) != 0 {
                    let err = errno
                    _ = Darwin.close(syncFD)
                    throw InternalError.io(code: err, detail: "fsync failed")
                }
                _ = Darwin.close(syncFD)
            }
        } catch {
            Self.logger.error(
                "Failed building temporary SQLite usage cache at \(tempURL.path, privacy: .private): \(error.localizedDescription, privacy: .public); preserving in-memory telemetry"
            )
            needsRebuild = true
            return
        }

        // Re-verify destination & sidecars right before unlinking stale sidecars and renaming.
        switch try validatePathsForWrite() {
        case .unwritable(let code, let path):
            Self.logger.error(
                "Usage cache path became unwritable before swap at \(path, privacy: .private) (errno \(code, privacy: .public)); preserving in-memory telemetry"
            )
            needsRebuild = true
            return
        case .ready:
            break
        }

        closeLocked()
        unlinkRegularSidecarIfPresent(walURL.path)
        unlinkRegularSidecarIfPresent(shmURL.path)
        unlinkRegularSidecarIfPresent(journalURL.path)

        if rename(tempURL.path, standardizedURL.path) != 0 {
            let err = errno
            Self.logger.error(
                "Failed swapping rebuilt usage cache into \(self.standardizedURL.path, privacy: .private) (errno \(err, privacy: .public)); preserving in-memory telemetry"
            )
            needsRebuild = true
            return
        }
        renamed = true

        // Open the freshly swapped WAL DB for subsequent fast incremental deltas.
        do {
            let handle = try openExistingReadWriteDatabase()
            db = handle
            openedFileInode = currentRegularFileInode(at: standardizedURL.path)
            needsRebuild = false
            enforcePermissions0600BestEffort()
        } catch {
            Self.logger.warning(
                "Rebuilt usage cache succeeded at \(self.standardizedURL.path, privacy: .private), but reopening WAL handle failed: \(error.localizedDescription, privacy: .public)"
            )
            closeLocked()
            openedFileInode = currentRegularFileInode(at: standardizedURL.path)
            needsRebuild = false
            enforcePermissions0600BestEffort()
        }
    }

    private static func merge(
        baseSnapshot: UsageCacheSnapshot?,
        delta: UsageCacheDelta,
        schemaVersion: Int
    ) -> UsageCacheSnapshot {
        var result = baseSnapshot ?? .empty(schemaVersion: schemaVersion)
        for key in delta.deletedDatabaseKeys {
            result.databases.removeValue(forKey: key)
        }
        for (key, entry) in delta.upsertedDatabases {
            result.databases[key] = entry
        }
        for key in delta.deletedTranscriptKeys {
            result.transcripts.removeValue(forKey: key)
        }
        for (key, entry) in delta.upsertedTranscripts {
            result.transcripts[key] = entry
        }
        for key in delta.deletedSummaryKeys {
            result.conversationSummaries.removeValue(forKey: key)
        }
        for (key, entry) in delta.upsertedSummaries {
            result.conversationSummaries[key] = entry
        }
        return UsageCacheSnapshot(
            schemaVersion: schemaVersion,
            databases: result.databases,
            transcripts: result.transcripts,
            conversationSummaries: result.conversationSummaries
        )
    }

    // MARK: - SQLite Open, Schema & Transactions

    private func openExistingReadWriteDatabase() throws -> OpaquePointer {
        var handle: OpaquePointer?
        let rc = sqlite3_open_v2(standardizedURL.path, &handle, SQLITE_OPEN_READWRITE, nil)
        guard rc == SQLITE_OK, let opened = handle else {
            let message = handle.flatMap { sqlite3_errmsg($0) }.map { String(cString: $0) }
                ?? "sqlite3_open_v2(\(rc))"
            if let h = handle {
                _ = sqlite3_close_v2(h)
            }
            throw InternalError.sqlite(code: rc, message: message)
        }

        do {
            try executeSQL(Self.walPragmasSQL, on: opened)
            return opened
        } catch {
            _ = sqlite3_close_v2(opened)
            throw error
        }
    }

    private func verifySchemaMatches(on handle: OpaquePointer) throws -> Bool {
        var stmt: OpaquePointer?
        let prepRC = sqlite3_prepare_v2(handle, Self.selectSchemaVersionSQL, -1, &stmt, nil)
        guard prepRC == SQLITE_OK, let activeStmt = stmt else {
            if let s = stmt { _ = sqlite3_finalize(s) }
            if prepRC == SQLITE_CORRUPT || prepRC == SQLITE_NOTADB {
                throw InternalError.sqlite(code: prepRC, message: Self.errorMessage(on: handle, code: prepRC))
            }
            // Missing cache_meta table or incompatible schema -> trigger rebuild.
            return false
        }
        defer { _ = sqlite3_finalize(activeStmt) }

        let stepRC = sqlite3_step(activeStmt)
        guard stepRC == SQLITE_ROW else {
            if stepRC == SQLITE_CORRUPT || stepRC == SQLITE_NOTADB {
                throw InternalError.sqlite(code: stepRC, message: Self.errorMessage(on: handle, code: stepRC))
            }
            return false
        }

        guard let rawVersion = Self.columnText(activeStmt, index: 0),
              let parsedVersion = Int(rawVersion),
              parsedVersion == expectedSchemaVersion else {
            return false
        }

        // Verify all required tables and exact column schemas by preparing the write statements.
        for sql in [Self.upsertDBEntrySQL, Self.upsertTranscriptEntrySQL, Self.upsertSummaryEntrySQL] {
            var checkStmt: OpaquePointer?
            let checkPrep = sqlite3_prepare_v2(handle, sql, -1, &checkStmt, nil)
            if let activeCheck = checkStmt {
                _ = sqlite3_finalize(activeCheck)
            }
            if checkPrep == SQLITE_CORRUPT || checkPrep == SQLITE_NOTADB {
                throw InternalError.sqlite(code: checkPrep, message: Self.errorMessage(on: handle, code: checkPrep))
            }
            guard checkPrep == SQLITE_OK else {
                return false
            }
        }

        return true
    }

    private func readSnapshot(from handle: OpaquePointer) throws -> UsageCacheSnapshot {
        try executeSQL("BEGIN DEFERRED;", on: handle)
        var transactionActive = true
        defer {
            if transactionActive {
                _ = sqlite3_exec(handle, "ROLLBACK;", nil, nil, nil)
            }
        }

        // 1. Verify schema_version
        do {
            var metaStmt: OpaquePointer?
            let prepRC = sqlite3_prepare_v2(handle, Self.selectSchemaVersionSQL, -1, &metaStmt, nil)
            guard prepRC == SQLITE_OK, let stmt = metaStmt else {
                if let s = metaStmt { _ = sqlite3_finalize(s) }
                throw InternalError.sqlite(code: prepRC, message: Self.errorMessage(on: handle, code: prepRC))
            }
            defer { _ = sqlite3_finalize(stmt) }

            let stepRC = sqlite3_step(stmt)
            guard stepRC == SQLITE_ROW else {
                throw InternalError.corruptData("Missing schema_version row in cache_meta")
            }
            guard let versionText = Self.columnText(stmt, index: 0),
                  let version = Int(versionText) else {
                throw InternalError.corruptData("Invalid schema_version value in cache_meta")
            }
            guard version == expectedSchemaVersion else {
                throw InternalError.corruptData(
                    "Schema version \(version) != expected \(expectedSchemaVersion)"
                )
            }
        }

        let decoder = JSONDecoder()

        // 2. Load db_entries
        var databases: [String: UsageCachedDatabaseEntry] = [:]
        do {
            var stmt: OpaquePointer?
            let prepRC = sqlite3_prepare_v2(handle, Self.selectDBEntriesSQL, -1, &stmt, nil)
            guard prepRC == SQLITE_OK, let active = stmt else {
                if let s = stmt { _ = sqlite3_finalize(s) }
                throw InternalError.sqlite(code: prepRC, message: Self.errorMessage(on: handle, code: prepRC))
            }
            defer { _ = sqlite3_finalize(active) }

            while true {
                let rc = sqlite3_step(active)
                if rc == SQLITE_DONE { break }
                guard rc == SQLITE_ROW else {
                    throw InternalError.sqlite(code: rc, message: Self.errorMessage(on: handle, code: rc))
                }
                guard let pathKey = Self.columnText(active, index: 0),
                      let rawInode = Self.columnRequiredInt64(active, index: 1),
                      let dbMtimeNs = Self.columnRequiredInt64(active, index: 2),
                      let dbSize = Self.columnRequiredInt64(active, index: 3),
                      let isForeignRaw = Self.columnRequiredInt64(active, index: 8),
                      let turnsBlob = Self.columnBlobData(active, index: 9) else {
                    throw InternalError.corruptData("Malformed row in db_entries")
                }
                let walMtimeNs = try Self.columnOptionalInt64(active, index: 4)
                let walSize = try Self.columnOptionalInt64(active, index: 5)
                let maxStepIndex = try Self.columnOptionalInt(active, index: 6)
                let completedStepCount = try Self.columnOptionalInt(active, index: 7)

                let turns: [RawUsageTurn]
                do {
                    turns = try decoder.decode([RawUsageTurn].self, from: turnsBlob)
                } catch {
                    throw InternalError.corruptData("Failed decoding db_entries.turns_blob: \(error.localizedDescription)")
                }

                databases[pathKey] = UsageCachedDatabaseEntry(
                    fingerprint: UsageDatabaseFingerprint(
                        dbInode: UInt64(bitPattern: rawInode),
                        dbMtimeNs: dbMtimeNs,
                        dbSize: dbSize,
                        walMtimeNs: walMtimeNs,
                        walSize: walSize
                    ),
                    turns: turns,
                    maxStepIndex: maxStepIndex,
                    completedStepCount: completedStepCount,
                    isForeign: isForeignRaw != 0
                )
            }
        }

        // 3. Load transcript_entries
        var transcripts: [String: UsageCachedTranscriptEntry] = [:]
        do {
            var stmt: OpaquePointer?
            let prepRC = sqlite3_prepare_v2(handle, Self.selectTranscriptEntriesSQL, -1, &stmt, nil)
            guard prepRC == SQLITE_OK, let active = stmt else {
                if let s = stmt { _ = sqlite3_finalize(s) }
                throw InternalError.sqlite(code: prepRC, message: Self.errorMessage(on: handle, code: prepRC))
            }
            defer { _ = sqlite3_finalize(active) }

            while true {
                let rc = sqlite3_step(active)
                if rc == SQLITE_DONE { break }
                guard rc == SQLITE_ROW else {
                    throw InternalError.sqlite(code: rc, message: Self.errorMessage(on: handle, code: rc))
                }
                guard let pathKey = Self.columnText(active, index: 0),
                      let rawInode = Self.columnRequiredInt64(active, index: 1),
                      let mtimeNs = Self.columnRequiredInt64(active, index: 2),
                      let size = Self.columnRequiredInt64(active, index: 3),
                      let parsedByteOffset = Self.columnRequiredInt64(active, index: 4),
                      let turnsBlob = Self.columnBlobData(active, index: 7) else {
                    throw InternalError.corruptData("Malformed row in transcript_entries")
                }
                let lastInheritedModel = try Self.columnOptionalText(active, index: 5)
                let prunedByDBConvID = try Self.columnOptionalText(active, index: 6)

                let turns: [RawUsageTurn]
                do {
                    turns = try decoder.decode([RawUsageTurn].self, from: turnsBlob)
                } catch {
                    throw InternalError.corruptData(
                        "Failed decoding transcript_entries.turns_blob: \(error.localizedDescription)"
                    )
                }

                transcripts[pathKey] = UsageCachedTranscriptEntry(
                    fingerprint: UsageTranscriptFingerprint(
                        inode: UInt64(bitPattern: rawInode),
                        mtimeNs: mtimeNs,
                        size: size
                    ),
                    turns: turns,
                    parsedByteOffset: parsedByteOffset,
                    lastInheritedModel: lastInheritedModel,
                    prunedByDBConversationID: prunedByDBConvID
                )
            }
        }

        // 4. Load summary_entries
        var summaries: [String: UsageCachedSummaryDBEntry] = [:]
        do {
            var stmt: OpaquePointer?
            let prepRC = sqlite3_prepare_v2(handle, Self.selectSummaryEntriesSQL, -1, &stmt, nil)
            guard prepRC == SQLITE_OK, let active = stmt else {
                if let s = stmt { _ = sqlite3_finalize(s) }
                throw InternalError.sqlite(code: prepRC, message: Self.errorMessage(on: handle, code: prepRC))
            }
            defer { _ = sqlite3_finalize(active) }

            while true {
                let rc = sqlite3_step(active)
                if rc == SQLITE_DONE { break }
                guard rc == SQLITE_ROW else {
                    throw InternalError.sqlite(code: rc, message: Self.errorMessage(on: handle, code: rc))
                }
                guard let pathKey = Self.columnText(active, index: 0),
                      let rawInode = Self.columnRequiredInt64(active, index: 1),
                      let dbMtimeNs = Self.columnRequiredInt64(active, index: 2),
                      let dbSize = Self.columnRequiredInt64(active, index: 3),
                      let rowsBlob = Self.columnBlobData(active, index: 6) else {
                    throw InternalError.corruptData("Malformed row in summary_entries")
                }
                let walMtimeNs = try Self.columnOptionalInt64(active, index: 4)
                let walSize = try Self.columnOptionalInt64(active, index: 5)

                let rows: [UsageCachedSummaryRow]
                do {
                    rows = try decoder.decode([UsageCachedSummaryRow].self, from: rowsBlob)
                } catch {
                    throw InternalError.corruptData(
                        "Failed decoding summary_entries.rows_blob: \(error.localizedDescription)"
                    )
                }

                summaries[pathKey] = UsageCachedSummaryDBEntry(
                    fingerprint: UsageDatabaseFingerprint(
                        dbInode: UInt64(bitPattern: rawInode),
                        dbMtimeNs: dbMtimeNs,
                        dbSize: dbSize,
                        walMtimeNs: walMtimeNs,
                        walSize: walSize
                    ),
                    rows: rows
                )
            }
        }

        try executeSQL("COMMIT;", on: handle)
        transactionActive = false

        return UsageCacheSnapshot(
            schemaVersion: expectedSchemaVersion,
            databases: databases,
            transcripts: transcripts,
            conversationSummaries: summaries
        )
    }

    private func populateFullSnapshotTransaction(
        on handle: OpaquePointer,
        snapshot: UsageCacheSnapshot
    ) throws {
        try executeSQL("BEGIN IMMEDIATE;", on: handle)
        var inTransaction = true
        defer {
            if inTransaction {
                _ = sqlite3_exec(handle, "ROLLBACK;", nil, nil, nil)
            }
        }

        // Write schema_version metadata.
        do {
            var stmt: OpaquePointer?
            let prepRC = sqlite3_prepare_v2(handle, Self.upsertMetaSQL, -1, &stmt, nil)
            guard prepRC == SQLITE_OK, let active = stmt else {
                if let s = stmt { _ = sqlite3_finalize(s) }
                throw InternalError.sqlite(code: prepRC, message: Self.errorMessage(on: handle, code: prepRC))
            }
            defer { _ = sqlite3_finalize(active) }

            try checkSQLiteOK(Self.bindText(active, index: 1, value: Self.schemaVersionMetaKey), on: handle)
            try checkSQLiteOK(Self.bindText(active, index: 2, value: String(expectedSchemaVersion)), on: handle)
            try stepDone(active, on: handle)
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]

        try upsertDatabases(snapshot.databases, on: handle, encoder: encoder)
        try upsertTranscripts(snapshot.transcripts, on: handle, encoder: encoder)
        try upsertSummaries(snapshot.conversationSummaries, on: handle, encoder: encoder)

        try executeSQL("COMMIT;", on: handle)
        inTransaction = false
    }

    private func applyDeltaTransaction(
        on handle: OpaquePointer,
        delta: UsageCacheDelta
    ) throws {
        try executeSQL("BEGIN IMMEDIATE;", on: handle)
        var inTransaction = true
        defer {
            if inTransaction {
                _ = sqlite3_exec(handle, "ROLLBACK;", nil, nil, nil)
            }
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]

        try deleteKeys(delta.deletedDatabaseKeys, sql: Self.deleteDBEntrySQL, on: handle)
        try upsertDatabases(delta.upsertedDatabases, on: handle, encoder: encoder)

        try deleteKeys(delta.deletedTranscriptKeys, sql: Self.deleteTranscriptEntrySQL, on: handle)
        try upsertTranscripts(delta.upsertedTranscripts, on: handle, encoder: encoder)

        try deleteKeys(delta.deletedSummaryKeys, sql: Self.deleteSummaryEntrySQL, on: handle)
        try upsertSummaries(delta.upsertedSummaries, on: handle, encoder: encoder)

        try executeSQL("COMMIT;", on: handle)
        inTransaction = false
    }

    private func deleteKeys(
        _ keys: [String],
        sql: String,
        on handle: OpaquePointer
    ) throws {
        guard !keys.isEmpty else { return }
        var stmt: OpaquePointer?
        let prepRC = sqlite3_prepare_v2(handle, sql, -1, &stmt, nil)
        guard prepRC == SQLITE_OK, let active = stmt else {
            if let s = stmt { _ = sqlite3_finalize(s) }
            throw InternalError.sqlite(code: prepRC, message: Self.errorMessage(on: handle, code: prepRC))
        }
        defer { _ = sqlite3_finalize(active) }

        for key in keys {
            _ = sqlite3_reset(active)
            _ = sqlite3_clear_bindings(active)
            try checkSQLiteOK(Self.bindText(active, index: 1, value: key), on: handle)
            try stepDone(active, on: handle)
        }
    }

    private func upsertDatabases(
        _ entries: [String: UsageCachedDatabaseEntry],
        on handle: OpaquePointer,
        encoder: JSONEncoder
    ) throws {
        guard !entries.isEmpty else { return }
        var stmt: OpaquePointer?
        let prepRC = sqlite3_prepare_v2(handle, Self.upsertDBEntrySQL, -1, &stmt, nil)
        guard prepRC == SQLITE_OK, let active = stmt else {
            if let s = stmt { _ = sqlite3_finalize(s) }
            throw InternalError.sqlite(code: prepRC, message: Self.errorMessage(on: handle, code: prepRC))
        }
        defer { _ = sqlite3_finalize(active) }

        for (pathKey, entry) in entries {
            let blob = try encoder.encode(entry.turns)
            _ = sqlite3_reset(active)
            _ = sqlite3_clear_bindings(active)
            try checkSQLiteOK(Self.bindText(active, index: 1, value: pathKey), on: handle)
            try checkSQLiteOK(
                sqlite3_bind_int64(active, 2, Int64(bitPattern: entry.fingerprint.dbInode)),
                on: handle
            )
            try checkSQLiteOK(sqlite3_bind_int64(active, 3, entry.fingerprint.dbMtimeNs), on: handle)
            try checkSQLiteOK(sqlite3_bind_int64(active, 4, entry.fingerprint.dbSize), on: handle)
            try checkSQLiteOK(
                Self.bindOptionalInt64(active, index: 5, value: entry.fingerprint.walMtimeNs),
                on: handle
            )
            try checkSQLiteOK(
                Self.bindOptionalInt64(active, index: 6, value: entry.fingerprint.walSize),
                on: handle
            )
            try checkSQLiteOK(
                Self.bindOptionalInt64(active, index: 7, value: entry.maxStepIndex.map(Int64.init)),
                on: handle
            )
            try checkSQLiteOK(
                Self.bindOptionalInt64(active, index: 8, value: entry.completedStepCount.map(Int64.init)),
                on: handle
            )
            try checkSQLiteOK(sqlite3_bind_int64(active, 9, entry.isForeign ? 1 : 0), on: handle)
            try checkSQLiteOK(Self.bindBlob(active, index: 10, data: blob), on: handle)
            try stepDone(active, on: handle)
        }
    }

    private func upsertTranscripts(
        _ entries: [String: UsageCachedTranscriptEntry],
        on handle: OpaquePointer,
        encoder: JSONEncoder
    ) throws {
        guard !entries.isEmpty else { return }
        var stmt: OpaquePointer?
        let prepRC = sqlite3_prepare_v2(handle, Self.upsertTranscriptEntrySQL, -1, &stmt, nil)
        guard prepRC == SQLITE_OK, let active = stmt else {
            if let s = stmt { _ = sqlite3_finalize(s) }
            throw InternalError.sqlite(code: prepRC, message: Self.errorMessage(on: handle, code: prepRC))
        }
        defer { _ = sqlite3_finalize(active) }

        for (pathKey, entry) in entries {
            let blob = try encoder.encode(entry.turns)
            _ = sqlite3_reset(active)
            _ = sqlite3_clear_bindings(active)
            try checkSQLiteOK(Self.bindText(active, index: 1, value: pathKey), on: handle)
            try checkSQLiteOK(
                sqlite3_bind_int64(active, 2, Int64(bitPattern: entry.fingerprint.inode)),
                on: handle
            )
            try checkSQLiteOK(sqlite3_bind_int64(active, 3, entry.fingerprint.mtimeNs), on: handle)
            try checkSQLiteOK(sqlite3_bind_int64(active, 4, entry.fingerprint.size), on: handle)
            try checkSQLiteOK(sqlite3_bind_int64(active, 5, entry.parsedByteOffset), on: handle)
            try checkSQLiteOK(
                Self.bindOptionalText(active, index: 6, value: entry.lastInheritedModel),
                on: handle
            )
            try checkSQLiteOK(
                Self.bindOptionalText(active, index: 7, value: entry.prunedByDBConversationID),
                on: handle
            )
            try checkSQLiteOK(Self.bindBlob(active, index: 8, data: blob), on: handle)
            try stepDone(active, on: handle)
        }
    }

    private func upsertSummaries(
        _ entries: [String: UsageCachedSummaryDBEntry],
        on handle: OpaquePointer,
        encoder: JSONEncoder
    ) throws {
        guard !entries.isEmpty else { return }
        var stmt: OpaquePointer?
        let prepRC = sqlite3_prepare_v2(handle, Self.upsertSummaryEntrySQL, -1, &stmt, nil)
        guard prepRC == SQLITE_OK, let active = stmt else {
            if let s = stmt { _ = sqlite3_finalize(s) }
            throw InternalError.sqlite(code: prepRC, message: Self.errorMessage(on: handle, code: prepRC))
        }
        defer { _ = sqlite3_finalize(active) }

        for (pathKey, entry) in entries {
            let blob = try encoder.encode(entry.rows)
            _ = sqlite3_reset(active)
            _ = sqlite3_clear_bindings(active)
            try checkSQLiteOK(Self.bindText(active, index: 1, value: pathKey), on: handle)
            try checkSQLiteOK(
                sqlite3_bind_int64(active, 2, Int64(bitPattern: entry.fingerprint.dbInode)),
                on: handle
            )
            try checkSQLiteOK(sqlite3_bind_int64(active, 3, entry.fingerprint.dbMtimeNs), on: handle)
            try checkSQLiteOK(sqlite3_bind_int64(active, 4, entry.fingerprint.dbSize), on: handle)
            try checkSQLiteOK(
                Self.bindOptionalInt64(active, index: 5, value: entry.fingerprint.walMtimeNs),
                on: handle
            )
            try checkSQLiteOK(
                Self.bindOptionalInt64(active, index: 6, value: entry.fingerprint.walSize),
                on: handle
            )
            try checkSQLiteOK(Self.bindBlob(active, index: 7, data: blob), on: handle)
            try stepDone(active, on: handle)
        }
    }

    // MARK: - POSIX Path Security, Header Probe & Permissions

    private func rejectAncestorSymlinks() throws {
        try rejectSymlink(at: standardizedURL)
    }

    private func rejectSymlink(at url: URL) throws {
        do {
            try AtomicFileStore.rejectIfSymlink(at: url)
        } catch let error as AtomicFileStoreError {
            if case .symlinkRejected(let path) = error {
                Self.logger.error("Rejected symlink at usage cache path \(path, privacy: .private)")
                throw AntigravityUsageCollectorError.storageCorrupted("Symlink rejected at cache path \(path)")
            }
            throw AntigravityUsageCollectorError.storageCorrupted(error.localizedDescription)
        }
    }

    private func validatePathsForRead() throws -> ReadValidationOutcome {
        try rejectAncestorSymlinks()

        // Validate primary file first.
        var primaryStat = stat()
        let primaryExists: Bool
        if lstat(standardizedURL.path, &primaryStat) == 0 {
            let fileType = primaryStat.st_mode & S_IFMT
            if fileType == S_IFLNK {
                Self.logger.error("Rejected symlink at usage cache path \(self.standardizedURL.path, privacy: .private)")
                throw AntigravityUsageCollectorError.storageCorrupted(
                    "Symlink rejected at cache path \(standardizedURL.path)"
                )
            }
            if fileType != S_IFREG {
                Self.logger.error("Rejected non-regular file at usage cache path \(self.standardizedURL.path, privacy: .private)")
                throw AntigravityUsageCollectorError.storageCorrupted(
                    "Non-regular file at cache path \(standardizedURL.path)"
                )
            }
            primaryExists = true
        } else {
            let err = errno
            if err == EACCES || err == EPERM {
                Self.logger.error("Permission denied reading usage cache at \(self.standardizedURL.path, privacy: .private)")
                throw AntigravityUsageCollectorError.permissionDenied(standardizedURL.path)
            }
            if err == ELOOP {
                throw AntigravityUsageCollectorError.storageCorrupted(
                    "Symlink loop rejected at cache path \(standardizedURL.path)"
                )
            }
            if err != ENOENT && err != ENOTDIR {
                return .unreadableIO(err, standardizedURL.path)
            }
            primaryExists = false
        }

        // Validate SQLite sidecars (-wal, -shm, -journal) even if primary is missing.
        var walOrShmPresent = false
        for (sidecarPath, isWalOrShm) in [
            (walURL.path, true),
            (shmURL.path, true),
            (journalURL.path, false)
        ] {
            var st = stat()
            if lstat(sidecarPath, &st) == 0 {
                let fileType = st.st_mode & S_IFMT
                if fileType == S_IFLNK {
                    Self.logger.error("Rejected symlink at usage cache sidecar \(sidecarPath, privacy: .private)")
                    throw AntigravityUsageCollectorError.storageCorrupted(
                        "Symlink rejected at cache path \(sidecarPath)"
                    )
                }
                if fileType != S_IFREG {
                    Self.logger.error("Rejected non-regular file at usage cache sidecar \(sidecarPath, privacy: .private)")
                    throw AntigravityUsageCollectorError.storageCorrupted(
                        "Non-regular file at cache path \(sidecarPath)"
                    )
                }
                if isWalOrShm {
                    walOrShmPresent = true
                    // Probe readability on existing -wal/-shm sidecars so EACCES surfaces explicitly.
                    let sidecarFD = open(sidecarPath, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
                    if sidecarFD >= 0 {
                        var fstatInfo = stat()
                        let isRegular = fstat(sidecarFD, &fstatInfo) == 0 && (fstatInfo.st_mode & S_IFMT) == S_IFREG
                        _ = Darwin.close(sidecarFD)
                        if !isRegular {
                            throw AntigravityUsageCollectorError.storageCorrupted(
                                "Non-regular file at cache path \(sidecarPath)"
                            )
                        }
                    } else {
                        let err = errno
                        if err == EACCES || err == EPERM {
                            Self.logger.error("Permission denied reading usage cache sidecar \(sidecarPath, privacy: .private)")
                            throw AntigravityUsageCollectorError.permissionDenied(sidecarPath)
                        }
                        if err == ELOOP {
                            throw AntigravityUsageCollectorError.storageCorrupted(
                                "Symlink rejected at cache path \(sidecarPath)"
                            )
                        }
                    }
                }
            } else {
                let err = errno
                if err == EACCES || err == EPERM {
                    Self.logger.error("Permission denied accessing usage cache sidecar \(sidecarPath, privacy: .private)")
                    throw AntigravityUsageCollectorError.permissionDenied(sidecarPath)
                }
                if err == ELOOP {
                    throw AntigravityUsageCollectorError.storageCorrupted(
                        "Symlink loop rejected at cache path \(sidecarPath)"
                    )
                }
            }
        }

        if !primaryExists {
            return .missing
        }
        return .present(walOrShmPresent: walOrShmPresent)
    }

    private func validatePathsForWrite() throws -> WriteValidationOutcome {
        try rejectAncestorSymlinks()

        var primaryExists = false
        var primaryInode: UInt64?

        for (index, path) in [standardizedURL.path, walURL.path, shmURL.path, journalURL.path].enumerated() {
            var st = stat()
            if lstat(path, &st) == 0 {
                let fileType = st.st_mode & S_IFMT
                if fileType == S_IFLNK {
                    Self.logger.error("Rejected symlink at usage cache path \(path, privacy: .private)")
                    throw AntigravityUsageCollectorError.storageCorrupted("Symlink rejected at cache path \(path)")
                }
                if fileType != S_IFREG {
                    Self.logger.error("Rejected non-regular file at usage cache path \(path, privacy: .private)")
                    throw AntigravityUsageCollectorError.storageCorrupted("Non-regular file at cache path \(path)")
                }
                if index == 0 {
                    primaryExists = true
                    primaryInode = UInt64(st.st_ino)
                }
            } else {
                let err = errno
                if err == ENOENT {
                    continue
                }
                if err == ELOOP {
                    throw AntigravityUsageCollectorError.storageCorrupted(
                        "Symlink loop rejected at cache path \(path)"
                    )
                }
                // Ordinary write-path failures (ENOTDIR, EACCES, EPERM, etc.) are non-fatal on write.
                return .unwritable(err, path)
            }
        }

        return .ready(primaryExists: primaryExists, primaryInode: primaryInode)
    }

    private func probeSQLiteHeader(forRead: Bool) throws -> HeaderProbeOutcome {
        let fd = open(standardizedURL.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else {
            let err = errno
            if err == ENOENT || err == ENOTDIR {
                return .missing
            }
            if err == ELOOP {
                throw AntigravityUsageCollectorError.storageCorrupted(
                    "Symlink rejected at cache path \(standardizedURL.path)"
                )
            }
            if err == EACCES || err == EPERM {
                if forRead {
                    Self.logger.error("Permission denied reading usage cache at \(self.standardizedURL.path, privacy: .private)")
                    throw AntigravityUsageCollectorError.permissionDenied(standardizedURL.path)
                }
                return .ioError(err)
            }
            return .ioError(err)
        }
        defer { _ = Darwin.close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0 else {
            return .ioError(errno)
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw AntigravityUsageCollectorError.storageCorrupted(
                "Non-regular file at cache path \(standardizedURL.path)"
            )
        }

        var header = [UInt8](repeating: 0, count: Self.sqliteMagicBytes.count)
        let targetCount = header.count
        var bytesRead = 0
        while bytesRead < targetCount {
            let n = header.withUnsafeMutableBytes { rawBuf -> Int in
                guard let base = rawBuf.baseAddress else { return 0 }
                return read(fd, base.advanced(by: bytesRead), rawBuf.count - bytesRead)
            }
            if n < 0 {
                if errno == EINTR { continue }
                return .ioError(errno)
            }
            if n == 0 {
                break
            }
            bytesRead += n
        }

        if bytesRead == Self.sqliteMagicBytes.count && header == Self.sqliteMagicBytes {
            return .sqlite3(inode: UInt64(st.st_ino))
        }
        return .nonSQLite
    }

    private func enforcePermissions0600BestEffort() {
        enforcePermissions0600BestEffort(paths: [standardizedURL.path, walURL.path, shmURL.path])
    }

    private func enforcePermissions0600BestEffort(paths: [String]) {
        for path in paths {
            let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
            guard fd >= 0 else { continue }
            var st = stat()
            if fstat(fd, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG {
                if (st.st_mode & 0o777) != Self.cachePermissions {
                    _ = fchmod(fd, Self.cachePermissions)
                }
            }
            _ = Darwin.close(fd)
        }
    }

    private func unlinkRegularSidecarIfPresent(_ path: String) {
        var st = stat()
        if lstat(path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG {
            _ = unlink(path)
        }
    }

    private func currentRegularFileInode(at path: String) -> UInt64? {
        var st = stat()
        guard lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            return nil
        }
        return UInt64(st.st_ino)
    }

    private static func makeImmutableReadOnlyURI(forPath path: String) -> String {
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

    // MARK: - SQLite C API Helpers

    private func executeSQL(_ sql: String, on handle: OpaquePointer) throws {
        let rc = sqlite3_exec(handle, sql, nil, nil, nil)
        guard rc == SQLITE_OK else {
            throw InternalError.sqlite(code: rc, message: Self.errorMessage(on: handle, code: rc))
        }
    }

    private func checkSQLiteOK(_ rc: Int32, on handle: OpaquePointer) throws {
        guard rc == SQLITE_OK else {
            throw InternalError.sqlite(code: rc, message: Self.errorMessage(on: handle, code: rc))
        }
    }

    private func stepDone(_ stmt: OpaquePointer, on handle: OpaquePointer) throws {
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE else {
            throw InternalError.sqlite(code: rc, message: Self.errorMessage(on: handle, code: rc))
        }
    }

    private static func errorMessage(on handle: OpaquePointer, code: Int32) -> String {
        if let cStr = sqlite3_errmsg(handle) {
            return "\(String(cString: cStr)) (code \(code))"
        }
        return "SQLite error \(code)"
    }

    private static func bindText(_ stmt: OpaquePointer, index: Int32, value: String) -> Int32 {
        var copy = value
        return copy.withUTF8 { utf8 in
            if utf8.isEmpty {
                return sqlite3_bind_text(stmt, index, "", 0, sqliteTransient)
            }
            return utf8.withMemoryRebound(to: CChar.self) { chars in
                sqlite3_bind_text(stmt, index, chars.baseAddress, Int32(chars.count), sqliteTransient)
            }
        }
    }

    private static func bindOptionalText(_ stmt: OpaquePointer, index: Int32, value: String?) -> Int32 {
        guard let value else {
            return sqlite3_bind_null(stmt, index)
        }
        return bindText(stmt, index: index, value: value)
    }

    private static func bindOptionalInt64(_ stmt: OpaquePointer, index: Int32, value: Int64?) -> Int32 {
        guard let value else {
            return sqlite3_bind_null(stmt, index)
        }
        return sqlite3_bind_int64(stmt, index, value)
    }

    private static func bindBlob(_ stmt: OpaquePointer, index: Int32, data: Data) -> Int32 {
        if data.isEmpty {
            return sqlite3_bind_blob(stmt, index, "", 0, sqliteTransient)
        }
        return data.withUnsafeBytes { rawBuffer in
            sqlite3_bind_blob64(
                stmt,
                index,
                rawBuffer.baseAddress,
                sqlite3_uint64(rawBuffer.count),
                sqliteTransient
            )
        }
    }

    private static func columnText(_ stmt: OpaquePointer, index: Int32) -> String? {
        guard sqlite3_column_type(stmt, index) == SQLITE_TEXT,
              let cStr = sqlite3_column_text(stmt, index) else {
            return nil
        }
        let byteCount = Int(sqlite3_column_bytes(stmt, index))
        if byteCount == 0 {
            return ""
        }
        let buffer = UnsafeBufferPointer(start: cStr, count: byteCount)
        return String(decoding: buffer, as: UTF8.self)
    }

    private static func columnOptionalText(_ stmt: OpaquePointer, index: Int32) throws -> String? {
        let colType = sqlite3_column_type(stmt, index)
        if colType == SQLITE_NULL {
            return nil
        }
        guard colType == SQLITE_TEXT, let value = columnText(stmt, index: index) else {
            throw InternalError.corruptData("Unexpected non-TEXT column type \(colType) at index \(index)")
        }
        return value
    }

    private static func columnRequiredInt64(_ stmt: OpaquePointer, index: Int32) -> Int64? {
        guard sqlite3_column_type(stmt, index) == SQLITE_INTEGER else {
            return nil
        }
        return sqlite3_column_int64(stmt, index)
    }

    private static func columnOptionalInt64(_ stmt: OpaquePointer, index: Int32) throws -> Int64? {
        let colType = sqlite3_column_type(stmt, index)
        if colType == SQLITE_NULL {
            return nil
        }
        guard colType == SQLITE_INTEGER else {
            throw InternalError.corruptData("Unexpected non-INTEGER column type \(colType) at index \(index)")
        }
        return sqlite3_column_int64(stmt, index)
    }

    private static func columnOptionalInt(_ stmt: OpaquePointer, index: Int32) throws -> Int? {
        guard let raw = try columnOptionalInt64(stmt, index: index) else {
            return nil
        }
        guard let narrowed = Int(exactly: raw) else {
            throw InternalError.corruptData("Integer overflow for Int column at index \(index)")
        }
        return narrowed
    }

    private static func columnBlobData(_ stmt: OpaquePointer, index: Int32) -> Data? {
        guard sqlite3_column_type(stmt, index) == SQLITE_BLOB else {
            return nil
        }
        let byteCount = Int(sqlite3_column_bytes(stmt, index))
        if byteCount == 0 {
            return Data()
        }
        guard let ptr = sqlite3_column_blob(stmt, index) else {
            return nil
        }
        return Data(bytes: ptr, count: byteCount)
    }
}

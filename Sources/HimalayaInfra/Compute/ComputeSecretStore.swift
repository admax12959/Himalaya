public import Foundation
import Darwin
import os

/// Supported application-private compute credentials stored in `compute/secrets.json` (`0o600`).
/// Never uses macOS Security.framework Keychain APIs, avoiding ad-hoc re-signing authorization prompts.
public enum ComputeSecretKey: String, Codable, Sendable, CaseIterable, Hashable {
    case huggingFaceToken = "HF_TOKEN"
    case cloudflareTunnelToken = "CF_TUNNEL_TOKEN"
}

/// Typed error surface for `ComputeSecretStore` and `ColabHistoryRedactor`.
public enum ComputeSecretStoreError: LocalizedError, Sendable, Equatable {
    case invalidSecretControlCharacters(ComputeSecretKey)
    case invalidSessionName(String)
    case corruptSecretsFile(String)
    case persistenceFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidSecretControlCharacters(let key):
            return "Credential \(key.rawValue) contains forbidden control characters"
        case .invalidSessionName(let name):
            return "Invalid Colab session name: \(name)"
        case .corruptSecretsFile(let detail):
            return "Unable to decode compute secrets file: \(detail)"
        case .persistenceFailed(let detail):
            return "Failed persisting compute secrets: \(detail)"
        }
    }
}

/// On-disk JSON payload persisted atomically with `0o600` permissions.
public struct ComputeSecretsPayload: Codable, Sendable, Equatable {
    public static let currentSchemaVersion = 1

    public let schemaVersion: Int
    public var huggingFaceToken: String?
    public var cloudflareTunnelToken: String?
    public var updatedAt: Date?

    public init(
        schemaVersion: Int = ComputeSecretsPayload.currentSchemaVersion,
        huggingFaceToken: String? = nil,
        cloudflareTunnelToken: String? = nil,
        updatedAt: Date? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.huggingFaceToken = huggingFaceToken
        self.cloudflareTunnelToken = cloudflareTunnelToken
        self.updatedAt = updatedAt
    }

    public var isEmpty: Bool {
        (huggingFaceToken?.isEmpty ?? true) && (cloudflareTunnelToken?.isEmpty ?? true)
    }

    public func token(for key: ComputeSecretKey) -> String? {
        switch key {
        case .huggingFaceToken:
            return huggingFaceToken
        case .cloudflareTunnelToken:
            return cloudflareTunnelToken
        }
    }

    public mutating func setToken(_ token: String?, for key: ComputeSecretKey) {
        switch key {
        case .huggingFaceToken:
            huggingFaceToken = token
        case .cloudflareTunnelToken:
            cloudflareTunnelToken = token
        }
    }
}

/// Serialized `0o600` atomic store for app-private compute secrets (`HF_TOKEN`, `CF_TUNNEL_TOKEN`).
/// Uses `AtomicFileStore` (`O_NOFOLLOW`, symlink rejection, `fsync`, atomic `rename`),
/// `FIFOPersistenceQueue`, and a `FileStamp`-validated in-memory snapshot cache with zero Keychain APIs.
public final class ComputeSecretStore: Sendable {
    private static let logger = Logger(subsystem: "dev.himalaya.infra", category: "ComputeSecretStore")

    private struct FileStamp: Equatable, Sendable {
        let dev: dev_t
        let ino: ino_t
        let size: off_t
        let mtimeSec: Int
        let mtimeNsec: Int
        let mode: mode_t

        init(_ st: stat) {
            self.dev = st.st_dev
            self.ino = st.st_ino
            self.size = st.st_size
            self.mtimeSec = st.st_mtimespec.tv_sec
            self.mtimeNsec = st.st_mtimespec.tv_nsec
            self.mode = st.st_mode
        }
    }

    private struct SnapshotCacheState: Sendable {
        var cachedPayload: ComputeSecretsPayload?
        var cachedStamp: FileStamp?
        var hasCachedAbsent: Bool = false
        var pendingWriteCount: Int = 0
    }

    public let fileURL: URL
    private let persistenceQueue: FIFOPersistenceQueue
    private let cacheLock = OSAllocatedUnfairLock(initialState: SnapshotCacheState())

    public init(
        fileURL: URL,
        persistenceQueue: FIFOPersistenceQueue = FIFOPersistenceQueue(label: "dev.himalaya.compute.secrets.fifo")
    ) {
        self.fileURL = fileURL.standardizedFileURL
        self.persistenceQueue = persistenceQueue
    }

    public convenience init(paths: AppSupportPaths = AppSupportPaths()) {
        self.init(fileURL: paths.computeSecretsFileURL)
    }

    /// Reads the current secrets payload synchronously, serializing behind any queued `persistenceQueue`
    /// mutations (when off the main thread) and serving a `FileStamp`-verified in-memory snapshot to eliminate
    /// redundant `open`/`read`/`JSONDecoder` syscalls.
    /// Fails closed on symlink, non-regular file, JSON corruption, or unsupported `schemaVersion`.
    public func load() throws -> ComputeSecretsPayload {
        let hasPendingWrites = cacheLock.withLock { $0.pendingWriteCount > 0 }
        if hasPendingWrites && !Thread.isMainThread {
            let semaphore = DispatchSemaphore(value: 0)
            let resultBox = OSAllocatedUnfairLock<Result<ComputeSecretsPayload, any Error>?>(initialState: nil)
            persistenceQueue.enqueue { [self] in
                let res = Result { try self.readSnapshotFromCacheOrDisk() }
                resultBox.withLock { $0 = res }
                semaphore.signal()
            }
            semaphore.wait()
            if let res = resultBox.withLock({ $0 }) {
                return try res.get()
            }
        }
        return try readSnapshotFromCacheOrDisk()
    }

    /// Non-blocking async read serialized strictly on `persistenceQueue`.
    public func loadAsync() async throws -> ComputeSecretsPayload {
        try await withCheckedThrowingContinuation { continuation in
            persistenceQueue.enqueue { [self] in
                continuation.resume(with: Result { try self.readSnapshotFromCacheOrDisk() })
            }
        }
    }

    /// Reads a single secret token value synchronously.
    public func token(for key: ComputeSecretKey) throws -> String? {
        try load().token(for: key)
    }

    /// Reads a single secret token value asynchronously on `persistenceQueue`.
    public func tokenAsync(for key: ComputeSecretKey) async throws -> String? {
        try await loadAsync().token(for: key)
    }

    /// Returns whether a non-empty secret is stored for `key`.
    public func hasToken(for key: ComputeSecretKey) throws -> Bool {
        guard let value = try token(for: key) else { return false }
        return !value.isEmpty
    }

    /// Returns a display-safe masked preview (never the full credential) or `nil` when unset.
    public func maskedPreview(for key: ComputeSecretKey) throws -> String? {
        guard let raw = try token(for: key), !raw.isEmpty else { return nil }
        return Self.maskSecret(raw)
    }

    /// Formats a display-safe masked representation of a secret string.
    public static func maskSecret(_ raw: String) -> String {
        let count = raw.count
        guard count > 8 else {
            return String(repeating: "*", count: max(4, count))
        }
        let prefix = raw.prefix(3)
        let suffix = raw.suffix(4)
        return "\(prefix)****\(suffix)"
    }

    /// Updates or removes a single secret atomically on the FIFO persistence queue.
    /// Fails closed if the existing `secrets.json` is unreadable, malformed, or uses an unsupported `schemaVersion`.
    public func setToken(_ rawValue: String?, for key: ComputeSecretKey) async throws {
        let normalized = try Self.validateAndNormalize(rawValue, for: key)
        let targetURL = fileURL
        let resultBox = OSAllocatedUnfairLock<(any Error)?>(initialState: nil)

        cacheLock.withLock { $0.pendingWriteCount += 1 }
        persistenceQueue.enqueue { [self] in
            defer {
                self.cacheLock.withLock { $0.pendingWriteCount = max(0, $0.pendingWriteCount - 1) }
            }
            do {
                let outcome = try Self.mutateOnDisk(at: targetURL) { payload in
                    payload.setToken(normalized, for: key)
                    payload.updatedAt = Date()
                }
                self.cacheLock.withLock { state in
                    state.cachedPayload = outcome.payload
                    state.cachedStamp = outcome.stamp
                    state.hasCachedAbsent = (outcome.stamp == nil)
                }
            } catch {
                self.invalidateCache()
                resultBox.withLock { $0 = error }
            }
        }

        await persistenceQueue.flush()
        if let err = resultBox.withLock({ $0 }) {
            throw err
        }
    }

    /// Atomically removes all persisted compute secrets.
    public func clearAll() async throws {
        let targetURL = fileURL
        let resultBox = OSAllocatedUnfairLock<(any Error)?>(initialState: nil)

        cacheLock.withLock { $0.pendingWriteCount += 1 }
        persistenceQueue.enqueue { [self] in
            defer {
                self.cacheLock.withLock { $0.pendingWriteCount = max(0, $0.pendingWriteCount - 1) }
            }
            do {
                try AtomicFileStore.rejectIfSymlink(at: targetURL)
                if FileManager.default.fileExists(atPath: targetURL.path) {
                    try FileManager.default.removeItem(at: targetURL)
                }
                self.cacheLock.withLock { state in
                    state.cachedPayload = ComputeSecretsPayload()
                    state.cachedStamp = nil
                    state.hasCachedAbsent = true
                }
            } catch {
                self.invalidateCache()
                resultBox.withLock { $0 = error }
            }
        }

        await persistenceQueue.flush()
        if let err = resultBox.withLock({ $0 }) {
            throw err
        }
    }

    /// Waits for all queued writes to complete.
    public func flush() async {
        await persistenceQueue.flush()
    }

    // MARK: - Internal Snapshot Cache & Fail-Closed Disk Helpers

    private func invalidateCache() {
        cacheLock.withLock { state in
            state.cachedPayload = nil
            state.cachedStamp = nil
            state.hasCachedAbsent = false
        }
    }

    private func readSnapshotFromCacheOrDisk() throws -> ComputeSecretsPayload {
        do {
            try AtomicFileStore.rejectIfSymlink(at: fileURL)
        } catch {
            invalidateCache()
            throw error
        }

        var st = stat()
        if lstat(fileURL.path, &st) != 0 {
            let err = errno
            if err == ENOENT {
                let empty = ComputeSecretsPayload()
                cacheLock.withLock { state in
                    state.cachedPayload = empty
                    state.cachedStamp = nil
                    state.hasCachedAbsent = true
                }
                return empty
            }
            invalidateCache()
            throw AtomicFileStoreError.openFailed(err, fileURL.path)
        }

        if (st.st_mode & S_IFMT) == S_IFLNK {
            invalidateCache()
            throw AtomicFileStoreError.symlinkRejected(fileURL.path)
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            invalidateCache()
            throw AtomicFileStoreError.nonRegularFileRejected(fileURL.path)
        }

        let currentStamp = FileStamp(st)
        if let hit = cacheLock.withLock({ state -> ComputeSecretsPayload? in
            if state.cachedStamp == currentStamp, let payload = state.cachedPayload {
                return payload
            }
            return nil
        }) {
            return hit
        }

        do {
            let loaded = try Self.readAndValidatePayload(at: fileURL)
            cacheLock.withLock { state in
                state.cachedPayload = loaded.payload
                state.cachedStamp = loaded.stamp
                state.hasCachedAbsent = (loaded.stamp == nil)
            }
            return loaded.payload
        } catch {
            invalidateCache()
            throw error
        }
    }

    private static func readAndValidatePayload(
        at url: URL
    ) throws -> (payload: ComputeSecretsPayload, stamp: FileStamp?) {
        try AtomicFileStore.rejectIfSymlink(at: url)
        var preStat = stat()
        if lstat(url.path, &preStat) != 0 {
            let err = errno
            if err == ENOENT {
                return (ComputeSecretsPayload(), nil)
            }
            throw AtomicFileStoreError.openFailed(err, url.path)
        }
        if (preStat.st_mode & S_IFMT) == S_IFLNK {
            throw AtomicFileStoreError.symlinkRejected(url.path)
        }

        let data = try AtomicFileStore.readData(at: url)
        var postStat = stat()
        let stamp = (lstat(url.path, &postStat) == 0) ? FileStamp(postStat) : FileStamp(preStat)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded: ComputeSecretsPayload
        do {
            decoded = try decoder.decode(ComputeSecretsPayload.self, from: data)
        } catch {
            throw ComputeSecretStoreError.corruptSecretsFile(error.localizedDescription)
        }
        guard decoded.schemaVersion == ComputeSecretsPayload.currentSchemaVersion else {
            throw ComputeSecretStoreError.corruptSecretsFile("Unsupported schema version \(decoded.schemaVersion)")
        }
        return (decoded, stamp)
    }

    private static func validateAndNormalize(_ rawValue: String?, for key: ComputeSecretKey) throws -> String? {
        guard let rawValue else { return nil }
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) {
            throw ComputeSecretStoreError.invalidSecretControlCharacters(key)
        }
        return trimmed
    }

    private static func mutateOnDisk(
        at url: URL,
        mutate: (inout ComputeSecretsPayload) -> Void
    ) throws -> (payload: ComputeSecretsPayload, stamp: FileStamp?) {
        try AtomicFileStore.rejectIfSymlink(at: url)
        let parentDir = url.deletingLastPathComponent()
        try AtomicFileStore.rejectIfSymlink(at: parentDir)
        try FileManager.default.createDirectory(
            at: parentDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try AtomicFileStore.rejectIfSymlink(at: parentDir)
        if chmod(parentDir.path, 0o700) != 0 {
            throw AtomicFileStoreError.writeFailed(errno, parentDir.path)
        }

        // Fail-closed: NEVER swallow decode errors or clobber unsupported schema versions.
        var payload = try readAndValidatePayload(at: url).payload

        mutate(&payload)

        if payload.isEmpty {
            try AtomicFileStore.rejectIfSymlink(at: url)
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
            return (ComputeSecretsPayload(), nil)
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        let encoded = try encoder.encode(payload)
        try AtomicFileStore.writeAtomically(encoded, to: url, permissions: 0o600)

        var postStat = stat()
        let stamp = (lstat(url.path, &postStat) == 0) ? FileStamp(postStat) : nil
        logger.debug("Persisted compute secrets atomically with 0600 permissions")
        return (payload, stamp)
    }
}

/// Outcome of redacting a `colab-cli` JSONL history file.
public enum ColabHistoryRedactionResult: Sendable, Equatable {
    case notFound
    case unchanged
    case redacted(replacements: Int)
}

/// Atomically rewrites `<HOME>/.config/colab-cli/history/<session>.jsonl` with `0o600` permissions,
/// scrubbing secrets in a single linear `O(N)` UTF-8 pass across all escaped representations:
/// 1. Raw secret literal
/// 2. Python `repr()` escaped forms (single- and double-quoted body variants)
/// 3. Single JSON-escaped forms (raw & `repr()` bodies, ASCII, UTF-8, and `\/` forward-slash escape)
/// 4. Double JSON-escaped forms (raw & `repr()` bodies, ASCII, UTF-8, and `\/` forward-slash escape)
public enum ColabHistoryRedactor {
    private static let logger = Logger(subsystem: "dev.himalaya.infra", category: "ColabHistoryRedactor")

    public static let defaultPlaceholder = "[REDACTED]"
    public static let minimumSecretLengthBytes = 4

    /// Validates `sessionName` strictly against `^[A-Za-z0-9][A-Za-z0-9._-]{0,62}$`
    /// and computes `<homeDirectory>/.config/colab-cli/history/<sessionName>.jsonl`.
    public static func historyFileURL(homeDirectory: URL, sessionName: String) throws -> URL {
        try validateSessionName(sessionName)
        return homeDirectory
            .appendingPathComponent(".config", isDirectory: true)
            .appendingPathComponent("colab-cli", isDirectory: true)
            .appendingPathComponent("history", isDirectory: true)
            .appendingPathComponent("\(sessionName).jsonl", isDirectory: false)
            .standardizedFileURL
    }

    /// Fail-closed validator enforcing `^[A-Za-z0-9][A-Za-z0-9._-]{0,62}$` with zero path traversal.
    public static func validateSessionName(_ sessionName: String) throws {
        let scalars = Array(sessionName.unicodeScalars)
        guard !scalars.isEmpty, scalars.count <= 63 else {
            throw ComputeSecretStoreError.invalidSessionName(sessionName)
        }
        let first = scalars[0]
        let firstAllowed = (first >= "a" && first <= "z")
            || (first >= "A" && first <= "Z")
            || (first >= "0" && first <= "9")
        guard firstAllowed else {
            throw ComputeSecretStoreError.invalidSessionName(sessionName)
        }
        let restAllowed = scalars.dropFirst().allSatisfy { s in
            (s >= "a" && s <= "z")
                || (s >= "A" && s <= "Z")
                || (s >= "0" && s <= "9")
                || s == "."
                || s == "_"
                || s == "-"
        }
        guard restAllowed, !sessionName.contains("..") else {
            throw ComputeSecretStoreError.invalidSessionName(sessionName)
        }
    }

    /// Generates all redaction needle variants for a set of secret strings, ordered longest-first
    /// so nested escapes are scrubbed cleanly before shorter substrings.
    /// Includes each secret's literal form, Base64-encoded UTF-8 form, Python `repr()` forms,
    /// and single/double JSON-escaped forms (including `\/`).
    /// Secrets shorter than `minimumSecretLengthBytes` (4 UTF-8 bytes) are skipped so short tokens
    /// cannot corrupt JSONL structure or key names.
    public static func redactionVariants(for secrets: [String]) -> [String] {
        var unique = Set<String>()
        for secret in secrets {
            guard secret.utf8.count >= minimumSecretLengthBytes else { continue }
            let base64Form = Data(secret.utf8).base64EncodedString()
            let primaryForms = base64Form.isEmpty ? [secret] : [secret, base64Form]

            for form in primaryForms {
                unique.insert(form)

                let reprSingle = pythonReprInner(form, quote: "'")
                let reprDouble = pythonReprInner(form, quote: "\"")
                unique.insert(reprSingle)
                unique.insert(reprDouble)

                let baseInputs = [form, reprSingle, reprDouble]
                for input in baseInputs {
                    let singleVariants = [
                        jsonStringBody(input, ensureASCII: false, escapeForwardSlashes: false),
                        jsonStringBody(input, ensureASCII: true, escapeForwardSlashes: false),
                        jsonStringBody(input, ensureASCII: false, escapeForwardSlashes: true),
                        jsonStringBody(input, ensureASCII: true, escapeForwardSlashes: true)
                    ]
                    for single in singleVariants {
                        unique.insert(single)
                        unique.insert(jsonStringBody(single, ensureASCII: false, escapeForwardSlashes: false))
                        unique.insert(jsonStringBody(single, ensureASCII: true, escapeForwardSlashes: false))
                        unique.insert(jsonStringBody(single, ensureASCII: false, escapeForwardSlashes: true))
                        unique.insert(jsonStringBody(single, ensureASCII: true, escapeForwardSlashes: true))
                    }
                }
            }
        }

        return unique
            .filter { !$0.isEmpty }
            .sorted { lhs, rhs in
                if lhs.utf8.count != rhs.utf8.count {
                    return lhs.utf8.count > rhs.utf8.count
                }
                return lhs < rhs
            }
    }

    private struct CompiledRedactor {
        let trie: ByteTrie
        let placeholderBytes: [UInt8]
        let placeholder: String
    }

    private static func compileRedactor(
        secrets: [String],
        placeholder: String
    ) -> CompiledRedactor? {
        let variants = redactionVariants(for: secrets).filter { $0 != placeholder }
        guard !variants.isEmpty else { return nil }

        var trie = ByteTrie()
        for variant in variants {
            var v = variant
            v.makeContiguousUTF8()
            v.utf8.withContiguousStorageIfAvailable { buf in
                trie.insert(buf)
            }
        }

        var placeholderCopy = placeholder
        placeholderCopy.makeContiguousUTF8()
        let placeholderBytes = Array(placeholderCopy.utf8)
        return CompiledRedactor(trie: trie, placeholderBytes: placeholderBytes, placeholder: placeholder)
    }

    /// Scrubs all secret escape forms from an in-memory string in a single linear `O(N)` UTF-8 streaming pass,
    /// avoiding multi-pass scanning and `O(N)` `replaceSubrange` memory shifts.
    public static func redactText(
        _ text: String,
        secrets: [String],
        placeholder: String = defaultPlaceholder
    ) -> (text: String, replacements: Int) {
        guard let compiled = compileRedactor(secrets: secrets, placeholder: placeholder) else {
            return (text, 0)
        }
        return redactText(text, compiled: compiled)
    }

    private static func redactText(
        _ text: String,
        compiled: CompiledRedactor
    ) -> (text: String, replacements: Int) {
        guard !text.isEmpty else {
            return (text, 0)
        }

        var contiguous = text
        contiguous.makeContiguousUTF8()

        return contiguous.utf8.withContiguousStorageIfAvailable { buf -> (String, Int) in
            let totalBytes = buf.count
            var output: [UInt8] = []
            var copyStart = 0
            var idx = 0
            var replacements = 0

            while idx < totalBytes {
                let matchedLen = compiled.trie.longestMatchLength(in: buf, from: idx)
                if matchedLen > 0 {
                    if replacements == 0 {
                        output.reserveCapacity(totalBytes)
                    }
                    if copyStart < idx {
                        output.append(contentsOf: UnsafeBufferPointer(rebasing: buf[copyStart..<idx]))
                    }
                    output.append(contentsOf: compiled.placeholderBytes)
                    replacements += 1
                    idx += matchedLen
                    copyStart = idx
                } else {
                    idx += 1
                }
            }

            guard replacements > 0 else {
                return (text, 0)
            }
            if copyStart < totalBytes {
                output.append(contentsOf: UnsafeBufferPointer(rebasing: buf[copyStart..<totalBytes]))
            }
            return (String(decoding: output, as: UTF8.self), replacements)
        } ?? (text, 0)
    }

    /// Atomically rewrites `fileURL` (`0o600`, leaf-symlink-rejected; user-UID dotfiles ancestor directory
    /// symlinks safely resolved) scrubbing all secret representations.
    @discardableResult
    public static func redact(
        fileURL: URL,
        secrets: [String],
        placeholder: String = defaultPlaceholder
    ) throws -> ColabHistoryRedactionResult {
        try redactInternal(
            fileURL: fileURL,
            secrets: secrets,
            placeholder: placeholder,
            allowUserOwnedLeafSymlink: false
        )
    }

    /// Executes `operation` and guarantees history redaction on success, thrown error, OR Task cancellation.
    /// Never silently swallows redaction errors: resolves user-owned symlink targets when encountered in dotfiles
    /// and emits a high-priority `os.Logger` error (plus `onRedactionFailure` callback) if redaction fails.
    public static func withGuaranteedRedaction<T: Sendable>(
        historyFileURL: URL,
        secrets: [String],
        onRedactionFailure: (@Sendable (any Error) -> Void)? = nil,
        operation: () async throws -> T
    ) async throws -> T {
        defer {
            do {
                _ = try redactInternal(
                    fileURL: historyFileURL,
                    secrets: secrets,
                    placeholder: defaultPlaceholder,
                    allowUserOwnedLeafSymlink: true
                )
            } catch {
                logger.error("CRITICAL: Failed redacting Colab CLI history at \(historyFileURL.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
                onRedactionFailure?(error)
            }
        }
        return try await operation()
    }

    /// Scans `<homeDirectory>/.config/colab-cli/history/*.jsonl` regular files (resolving user-UID
    /// dotfiles ancestor symlinks while skipping leaf symlinks) and scrubs all literal, Base64, and
    /// JSON-escaped representations of `secrets` in place (`0o600`).
    /// Returns the total number of secret occurrences replaced across all history files.
    @discardableResult
    public static func scrubAllHistoryFiles(
        homeDirectory: URL,
        secrets: [String],
        onRedactionFailure: (@Sendable (any Error) -> Void)? = nil
    ) -> Int {
        guard let compiled = compileRedactor(secrets: secrets, placeholder: defaultPlaceholder) else {
            return 0
        }

        let historyDir = homeDirectory
            .appendingPathComponent(".config", isDirectory: true)
            .appendingPathComponent("colab-cli", isDirectory: true)
            .appendingPathComponent("history", isDirectory: true)
            .standardizedFileURL

        let currentUID = getuid()
        let resolvedHistoryDir: URL
        do {
            guard let dir = try resolveUserOwnedDirectoryIfPresent(historyDir, expectedUID: currentUID) else {
                return 0
            }
            resolvedHistoryDir = dir
        } catch {
            logger.error("CRITICAL: Failed resolving Colab CLI history directory during startup scrub: \(error.localizedDescription, privacy: .public)")
            onRedactionFailure?(error)
            return 0
        }

        let entries: [URL]
        do {
            entries = try FileManager.default.contentsOfDirectory(
                at: resolvedHistoryDir,
                includingPropertiesForKeys: nil,
                options: [.skipsSubdirectoryDescendants]
            )
        } catch {
            logger.error("CRITICAL: Failed listing Colab CLI history directory during startup scrub: \(error.localizedDescription, privacy: .public)")
            onRedactionFailure?(error)
            return 0
        }

        var totalReplacements = 0
        for entry in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            guard entry.pathExtension == "jsonl" else { continue }
            var st = stat()
            if lstat(entry.path, &st) != 0 {
                let err = errno
                if err == ENOENT { continue }
                let fsErr = AtomicFileStoreError.openFailed(err, entry.path)
                logger.error("CRITICAL: Failed stating Colab CLI history file \(entry.lastPathComponent, privacy: .public): \(fsErr.localizedDescription, privacy: .public)")
                onRedactionFailure?(fsErr)
                continue
            }

            let mode = st.st_mode & S_IFMT
            if mode == S_IFLNK {
                logger.warning("Skipping leaf symlink in Colab CLI history directory during startup scrub: \(entry.lastPathComponent, privacy: .public)")
                continue
            }
            guard mode == S_IFREG else {
                let nonRegErr = AtomicFileStoreError.nonRegularFileRejected(entry.path)
                logger.error("CRITICAL: Non-regular entry in Colab CLI history directory \(entry.lastPathComponent, privacy: .public): \(nonRegErr.localizedDescription, privacy: .public)")
                onRedactionFailure?(nonRegErr)
                continue
            }
            guard st.st_uid == currentUID else {
                let permErr = AtomicFileStoreError.openFailed(EPERM, entry.path)
                logger.error("CRITICAL: Foreign-UID history file skipped \(entry.lastPathComponent, privacy: .public): \(permErr.localizedDescription, privacy: .public)")
                onRedactionFailure?(permErr)
                continue
            }

            do {
                let outcome = try redactRegularFile(at: entry, compiled: compiled)
                if case .redacted(let replacements) = outcome {
                    totalReplacements += replacements
                }
            } catch {
                logger.error("CRITICAL: Failed scrubbing Colab CLI history file \(entry.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
                onRedactionFailure?(error)
            }
        }
        return totalReplacements
    }

    // MARK: - User-UID Safe Path Resolution & Atomic Redaction

    private static func redactInternal(
        fileURL: URL,
        secrets: [String],
        placeholder: String,
        allowUserOwnedLeafSymlink: Bool
    ) throws -> ColabHistoryRedactionResult {
        let resolvedURL = try resolveSafeHistoryTargetURL(
            fileURL,
            allowUserOwnedLeafSymlink: allowUserOwnedLeafSymlink
        )
        guard let targetURL = resolvedURL else {
            return .notFound
        }
        guard let compiled = compileRedactor(secrets: secrets, placeholder: placeholder) else {
            if chmod(targetURL.path, 0o600) != 0 {
                throw AtomicFileStoreError.writeFailed(errno, targetURL.path)
            }
            return .unchanged
        }
        return try redactRegularFile(at: targetURL, compiled: compiled)
    }

    private static func redactRegularFile(
        at targetURL: URL,
        compiled: CompiledRedactor
    ) throws -> ColabHistoryRedactionResult {
        let rawData = try AtomicFileStore.readData(at: targetURL)
        let originalText = String(decoding: rawData, as: UTF8.self)
        let (scrubbedText, replacements) = redactText(originalText, compiled: compiled)

        if replacements == 0 {
            if chmod(targetURL.path, 0o600) != 0 {
                throw AtomicFileStoreError.writeFailed(errno, targetURL.path)
            }
            return .unchanged
        }

        try AtomicFileStore.writeAtomically(
            Data(scrubbedText.utf8),
            to: targetURL,
            permissions: 0o600
        )
        return .redacted(replacements: replacements)
    }

    /// Resolves user-owned (`getuid()`) ancestor directory symlinks (e.g. GNU Stow / Chezmoi / Home-Manager dotfiles)
    /// while strictly rejecting cross-UID symlinks, non-regular files, and (unless `allowUserOwnedLeafSymlink`)
    /// leaf file symlinks. Returns `nil` when the file or an ancestor directory does not exist.
    private static func resolveSafeHistoryTargetURL(
        _ fileURL: URL,
        allowUserOwnedLeafSymlink: Bool
    ) throws -> URL? {
        let currentUID = getuid()
        let standardized = fileURL.standardizedFileURL
        let parentURL = standardized.deletingLastPathComponent()

        guard let resolvedParent = try resolveUserOwnedDirectoryIfPresent(parentURL, expectedUID: currentUID) else {
            // Even if parent doesn't exist, check if a component was rejected above; otherwise file is absent.
            return nil
        }

        let candidateLeaf = resolvedParent.appendingPathComponent(standardized.lastPathComponent, isDirectory: false)
        var leafStat = stat()
        if lstat(candidateLeaf.path, &leafStat) != 0 {
            if errno == ENOENT {
                return nil
            }
            throw AtomicFileStoreError.openFailed(errno, candidateLeaf.path)
        }

        let mode = leafStat.st_mode & S_IFMT
        if mode == S_IFLNK {
            guard allowUserOwnedLeafSymlink, leafStat.st_uid == currentUID else {
                throw AtomicFileStoreError.symlinkRejected(standardized.path)
            }
            guard let realLeafPath = resolveRealPath(candidateLeaf.path) else {
                throw AtomicFileStoreError.symlinkRejected(standardized.path)
            }
            var targetStat = stat()
            guard lstat(realLeafPath, &targetStat) == 0,
                  (targetStat.st_mode & S_IFMT) == S_IFREG,
                  targetStat.st_uid == currentUID
            else {
                throw AtomicFileStoreError.symlinkRejected(standardized.path)
            }
            let realLeafURL = URL(fileURLWithPath: realLeafPath, isDirectory: false)
            try AtomicFileStore.rejectIfSymlink(at: realLeafURL)
            logger.warning("Resolved user-owned history file symlink for secret redaction: \(standardized.lastPathComponent, privacy: .public)")
            return realLeafURL
        }

        guard mode == S_IFREG else {
            throw AtomicFileStoreError.nonRegularFileRejected(candidateLeaf.path)
        }
        guard leafStat.st_uid == currentUID else {
            throw AtomicFileStoreError.openFailed(EPERM, candidateLeaf.path)
        }
        return candidateLeaf
    }

    private static func resolveUserOwnedDirectoryIfPresent(_ dirURL: URL, expectedUID: uid_t) throws -> URL? {
        let components = dirURL.standardizedFileURL.pathComponents
        guard !components.isEmpty else { return nil }

        var currentURL = URL(fileURLWithPath: "/", isDirectory: true)
        for component in components where component != "/" {
            let nextURL = currentURL.appendingPathComponent(component, isDirectory: true)
            var st = stat()
            if lstat(nextURL.path, &st) != 0 {
                if errno == ENOENT {
                    return nil
                }
                throw AtomicFileStoreError.openFailed(errno, nextURL.path)
            }

            let fmt = st.st_mode & S_IFMT
            if fmt == S_IFLNK {
                if isAllowedSystemRootSymlink(path: nextURL.path, statInfo: st) {
                    guard let realSys = resolveRealPath(nextURL.path) else {
                        throw AtomicFileStoreError.symlinkRejected(nextURL.path)
                    }
                    currentURL = URL(fileURLWithPath: realSys, isDirectory: true)
                    continue
                }
                guard st.st_uid == expectedUID,
                      let realDir = resolveRealPath(nextURL.path)
                else {
                    throw AtomicFileStoreError.symlinkRejected(nextURL.path)
                }
                var realSt = stat()
                guard lstat(realDir, &realSt) == 0,
                      (realSt.st_mode & S_IFMT) == S_IFDIR,
                      realSt.st_uid == expectedUID
                else {
                    throw AtomicFileStoreError.symlinkRejected(nextURL.path)
                }
                let resolvedDirURL = URL(fileURLWithPath: realDir, isDirectory: true)
                try AtomicFileStore.rejectIfSymlink(at: resolvedDirURL)
                currentURL = resolvedDirURL
            } else if fmt == S_IFDIR {
                currentURL = nextURL
            } else {
                throw AtomicFileStoreError.nonRegularFileRejected(nextURL.path)
            }
        }
        try AtomicFileStore.rejectIfSymlink(at: currentURL)
        return currentURL
    }

    private static func isAllowedSystemRootSymlink(path: String, statInfo: stat) -> Bool {
        guard statInfo.st_uid == 0 else { return false }
        return path == "/var" || path == "/tmp" || path == "/etc"
    }

    private static func resolveRealPath(_ path: String) -> String? {
        guard let resolvedPtr = realpath(path, nil) else {
            return nil
        }
        defer { free(resolvedPtr) }
        return String(cString: resolvedPtr)
    }

    // MARK: - Single-Pass UTF-8 Byte Trie

    private struct ByteTrie {
        private var rootChildren: [Int32] = Array(repeating: -1, count: 256)
        private var nodeEdges: [[(byte: UInt8, next: Int32)]] = [[]]
        private var isTerminal: [Bool] = [false]

        mutating func insert(_ utf8: UnsafeBufferPointer<UInt8>) {
            guard !utf8.isEmpty else { return }
            let first = Int(utf8[0])
            var current = rootChildren[first]
            if current == -1 {
                current = Int32(nodeEdges.count)
                rootChildren[first] = current
                nodeEdges.append([])
                isTerminal.append(false)
            }
            if utf8.count > 1 {
                for idx in 1..<utf8.count {
                    let b = utf8[idx]
                    let nodeIdx = Int(current)
                    if let existing = nodeEdges[nodeIdx].first(where: { $0.byte == b }) {
                        current = existing.next
                    } else {
                        let next = Int32(nodeEdges.count)
                        nodeEdges[nodeIdx].append((b, next))
                        nodeEdges.append([])
                        isTerminal.append(false)
                        current = next
                    }
                }
            }
            isTerminal[Int(current)] = true
        }

        @inline(__always)
        func longestMatchLength(in buf: UnsafeBufferPointer<UInt8>, from start: Int) -> Int {
            let count = buf.count
            guard start < count else { return 0 }
            var current = rootChildren[Int(buf[start])]
            if current == -1 { return 0 }
            var bestLen = isTerminal[Int(current)] ? 1 : 0
            var pos = start + 1
            while pos < count {
                let b = buf[pos]
                let edges = nodeEdges[Int(current)]
                var matchedNext: Int32 = -1
                for edge in edges where edge.byte == b {
                    matchedNext = edge.next
                    break
                }
                if matchedNext == -1 { break }
                current = matchedNext
                pos += 1
                if isTerminal[Int(current)] {
                    bestLen = pos - start
                }
            }
            return bestLen
        }
    }

    // MARK: - Escaping Helpers (Python repr & JSON)

    private static func pythonReprInner(_ input: String, quote: Character) -> String {
        var out = String()
        out.reserveCapacity(input.count + 8)
        for scalar in input.unicodeScalars {
            switch scalar.value {
            case 0x5C: // \
                out.append("\\\\")
            case 0x27 where quote == "'": // '
                out.append("\\'")
            case 0x22 where quote == "\"": // "
                out.append("\\\"")
            case 0x09: // \t
                out.append("\\t")
            case 0x0A: // \n
                out.append("\\n")
            case 0x0D: // \r
                out.append("\\r")
            case 0x00...0x1F, 0x7F:
                out.append(String(format: "\\x%02x", scalar.value))
            default:
                out.unicodeScalars.append(scalar)
            }
        }
        return out
    }

    private static func jsonStringBody(
        _ input: String,
        ensureASCII: Bool,
        escapeForwardSlashes: Bool
    ) -> String {
        var out = String()
        out.reserveCapacity(input.count + 8)
        for scalar in input.unicodeScalars {
            switch scalar.value {
            case 0x22: // "
                out.append("\\\"")
            case 0x5C: // \
                out.append("\\\\")
            case 0x2F where escapeForwardSlashes: // /
                out.append("\\/")
            case 0x08:
                out.append("\\b")
            case 0x0C:
                out.append("\\f")
            case 0x0A:
                out.append("\\n")
            case 0x0D:
                out.append("\\r")
            case 0x09:
                out.append("\\t")
            case 0x00...0x1F:
                out.append(String(format: "\\u%04x", scalar.value))
            default:
                if ensureASCII && scalar.value > 0x7E {
                    if scalar.value <= 0xFFFF {
                        out.append(String(format: "\\u%04x", scalar.value))
                    } else {
                        let adjusted = scalar.value - 0x10000
                        let high = 0xD800 + (adjusted >> 10)
                        let low = 0xDC00 + (adjusted & 0x3FF)
                        out.append(String(format: "\\u%04x\\u%04x", high, low))
                    }
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out
    }
}

public import Foundation
import CryptoKit
import Darwin
import os

public enum ComputeSecretKey: String, Codable, Sendable, CaseIterable, Hashable {
    case huggingFaceToken = "HF_TOKEN"
    case cloudflareTunnelToken = "CF_TUNNEL_TOKEN"
    case larkWebhookURL = "LARK_WEBHOOK_URL"
    case larkWebhookSecret = "LARK_WEBHOOK_SECRET"
}

public enum ComputeSecretStoreError: LocalizedError, Sendable, Equatable {
    case invalidSecretControlCharacters(ComputeSecretKey)
    case invalidSessionName(String)
    case corruptSecretsFile(String)
    case persistenceFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidSecretControlCharacters(let k): return "Credential \(k.rawValue) contains forbidden control characters"
        case .invalidSessionName(let n): return "Invalid Colab session name: \(n)"
        case .corruptSecretsFile(let d): return "Unable to decode compute secrets file: \(d)"
        case .persistenceFailed(let d): return "Failed persisting compute secrets: \(d)"
        }
    }
}

/// Persisted compute credentials (`secrets.json`, schema v1).
/// Stores optional Hugging Face access token and optional Cloudflare Named Tunnel token with 0600 permissions.
public struct ComputeSecretsPayload: Codable, Sendable, Equatable {
    public static let currentSchemaVersion = 1

    public let schemaVersion: Int
    public var huggingFaceToken: String?
    public var cloudflareTunnelToken: String?
    public var larkWebhookURL: String?
    public var larkWebhookSecret: String?
    public var updatedAt: Date?

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, huggingFaceToken, cloudflareTunnelToken, larkWebhookURL, larkWebhookSecret, updatedAt
    }

    public init(
        schemaVersion: Int = ComputeSecretsPayload.currentSchemaVersion,
        huggingFaceToken: String? = nil,
        cloudflareTunnelToken: String? = nil,
        larkWebhookURL: String? = nil,
        larkWebhookSecret: String? = nil,
        updatedAt: Date? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.huggingFaceToken = huggingFaceToken
        self.cloudflareTunnelToken = cloudflareTunnelToken
        self.larkWebhookURL = larkWebhookURL
        self.larkWebhookSecret = larkWebhookSecret
        self.updatedAt = updatedAt
    }

    public var isEmpty: Bool {
        (huggingFaceToken?.isEmpty ?? true)
            && (cloudflareTunnelToken?.isEmpty ?? true)
            && (larkWebhookURL?.isEmpty ?? true)
            && (larkWebhookSecret?.isEmpty ?? true)
    }

    public func token(for key: ComputeSecretKey) -> String? {
        switch key {
        case .huggingFaceToken: return huggingFaceToken
        case .cloudflareTunnelToken: return cloudflareTunnelToken
        case .larkWebhookURL: return larkWebhookURL
        case .larkWebhookSecret: return larkWebhookSecret
        }
    }

    public mutating func setToken(_ token: String?, for key: ComputeSecretKey) {
        switch key {
        case .huggingFaceToken: huggingFaceToken = token
        case .cloudflareTunnelToken: cloudflareTunnelToken = token
        case .larkWebhookURL: larkWebhookURL = token
        case .larkWebhookSecret: larkWebhookSecret = token
        }
    }
}

public final class ComputeSecretStore: Sendable {
    private static let logger = Logger(subsystem: "dev.himalaya.infra", category: "ComputeSecretStore")

    private struct FileStamp: Equatable, Sendable {
        let dev: dev_t; let ino: ino_t; let size: off_t; let mtimeSec: Int; let mtimeNsec: Int; let mode: mode_t
        init(_ st: stat) { dev = st.st_dev; ino = st.st_ino; size = st.st_size; mtimeSec = st.st_mtimespec.tv_sec; mtimeNsec = st.st_mtimespec.tv_nsec; mode = st.st_mode }
    }

    private struct SnapshotCacheState: Sendable {
        var cachedPayload: ComputeSecretsPayload?
        var cachedStamp: FileStamp?
        var hasCachedAbsent = false
        var pendingWriteCount = 0
    }

    public let fileURL: URL
    private let persistenceQueue: FIFOPersistenceQueue
    private let cacheLock = OSAllocatedUnfairLock(initialState: SnapshotCacheState())

    public init(fileURL: URL, persistenceQueue: FIFOPersistenceQueue = FIFOPersistenceQueue(label: "dev.himalaya.compute.secrets.fifo")) {
        self.fileURL = fileURL.standardizedFileURL
        self.persistenceQueue = persistenceQueue
    }

    public convenience init(paths: AppSupportPaths = AppSupportPaths()) { self.init(fileURL: paths.computeSecretsFileURL) }

    /// Synchronizes with pending queued writes without returning stale cached values or deadlocking MainThread.
    public func load() throws -> ComputeSecretsPayload {
        if cacheLock.withLock({ $0.pendingWriteCount > 0 }) {
            if !Thread.isMainThread {
                let sem = DispatchSemaphore(value: 0)
                let box = OSAllocatedUnfairLock<Result<ComputeSecretsPayload, any Error>?>(initialState: nil)
                persistenceQueue.enqueue { [self] in
                    let res = Result { try self.readSnapshotFromCacheOrDisk(allowCache: true) }
                    box.withLock { $0 = res }; sem.signal()
                }
                sem.wait()
                if let res = box.withLock({ $0 }) { return try res.get() }
            } else {
                _ = persistenceQueue.flushSynchronously(timeoutMs: 2_000)
                if cacheLock.withLock({ $0.pendingWriteCount > 0 }) {
                    return try Self.readAndValidatePayload(at: fileURL).payload
                }
            }
        }
        return try readSnapshotFromCacheOrDisk(allowCache: true)
    }

    public func loadAsync() async throws -> ComputeSecretsPayload {
        try await withCheckedThrowingContinuation { cont in
            persistenceQueue.enqueue { [self] in cont.resume(with: Result { try self.readSnapshotFromCacheOrDisk(allowCache: true) }) }
        }
    }

    public func token(for key: ComputeSecretKey) throws -> String? { try load().token(for: key) }
    public func tokenAsync(for key: ComputeSecretKey) async throws -> String? { try await loadAsync().token(for: key) }
    public func hasToken(for key: ComputeSecretKey) throws -> Bool { !(try token(for: key) ?? "").isEmpty }
    public func maskedPreview(for key: ComputeSecretKey) throws -> String? { try token(for: key).flatMap { $0.isEmpty ? nil : Self.maskSecret($0) } }
    public func flush() async { await persistenceQueue.flush() }

    public static func maskSecret(_ raw: String) -> String {
        raw.count > 8 ? "\(raw.prefix(3))****\(raw.suffix(4))" : String(repeating: "*", count: max(4, raw.count))
    }

    public func setToken(_ rawValue: String?, for key: ComputeSecretKey) async throws {
        let normalized = try Self.validateAndNormalize(rawValue, for: key)
        let targetURL = fileURL
        try await enqueueMutation {
            try Self.mutateOnDisk(at: targetURL) { $0.setToken(normalized, for: key); $0.updatedAt = Date() }
        }
    }

    public func clearAll() async throws {
        let targetURL = fileURL
        try await enqueueMutation {
            try AtomicFileStore.rejectIfSymlink(at: targetURL)
            if FileManager.default.fileExists(atPath: targetURL.path) { try FileManager.default.removeItem(at: targetURL) }
            return (ComputeSecretsPayload(), nil)
        }
    }

    // MARK: - Internal Helpers

    private func enqueueMutation(_ work: @escaping @Sendable () throws -> (payload: ComputeSecretsPayload, stamp: FileStamp?)) async throws {
        let errorBox = OSAllocatedUnfairLock<(any Error)?>(initialState: nil)
        cacheLock.withLock { $0.pendingWriteCount += 1 }
        persistenceQueue.enqueue { [self] in
            defer { self.cacheLock.withLock { $0.pendingWriteCount = max(0, $0.pendingWriteCount - 1) } }
            do {
                let out = try work()
                self.cacheLock.withLock { st in st.cachedPayload = out.payload; st.cachedStamp = out.stamp; st.hasCachedAbsent = (out.stamp == nil) }
            } catch {
                self.invalidateCache()
                errorBox.withLock { $0 = error }
            }
        }
        await persistenceQueue.flush()
        if let err = errorBox.withLock({ $0 }) { throw err }
    }

    private func invalidateCache() {
        cacheLock.withLock { st in st.cachedPayload = nil; st.cachedStamp = nil; st.hasCachedAbsent = false }
    }

    private func readSnapshotFromCacheOrDisk(allowCache: Bool) throws -> ComputeSecretsPayload {
        do { try AtomicFileStore.rejectIfSymlink(at: fileURL) } catch { invalidateCache(); throw error }
        var st = stat()
        if lstat(fileURL.path, &st) != 0 {
            let err = errno
            if err == ENOENT {
                let empty = ComputeSecretsPayload()
                cacheLock.withLock { $0.cachedPayload = empty; $0.cachedStamp = nil; $0.hasCachedAbsent = true }
                return empty
            }
            invalidateCache(); throw AtomicFileStoreError.openFailed(err, fileURL.path)
        }
        let fmt = st.st_mode & S_IFMT
        if fmt == S_IFLNK { invalidateCache(); throw AtomicFileStoreError.symlinkRejected(fileURL.path) }
        guard fmt == S_IFREG else { invalidateCache(); throw AtomicFileStoreError.nonRegularFileRejected(fileURL.path) }

        let stamp = FileStamp(st)
        if allowCache, let hit = cacheLock.withLock({ ($0.pendingWriteCount == 0 && $0.cachedStamp == stamp) ? $0.cachedPayload : nil }) { return hit }
        do {
            let loaded = try Self.readAndValidatePayload(at: fileURL)
            cacheLock.withLock { $0.cachedPayload = loaded.payload; $0.cachedStamp = loaded.stamp; $0.hasCachedAbsent = (loaded.stamp == nil) }
            return loaded.payload
        } catch { invalidateCache(); throw error }
    }

    private static func readAndValidatePayload(at url: URL) throws -> (payload: ComputeSecretsPayload, stamp: FileStamp?) {
        try AtomicFileStore.rejectIfSymlink(at: url)
        var pre = stat()
        if lstat(url.path, &pre) != 0 {
            if errno == ENOENT { return (ComputeSecretsPayload(), nil) }
            throw AtomicFileStoreError.openFailed(errno, url.path)
        }
        if (pre.st_mode & S_IFMT) == S_IFLNK { throw AtomicFileStoreError.symlinkRejected(url.path) }
        let data = try AtomicFileStore.readData(at: url)
        var post = stat()
        let stamp = (lstat(url.path, &post) == 0) ? FileStamp(post) : FileStamp(pre)
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let decoded: ComputeSecretsPayload
        do { decoded = try decoder.decode(ComputeSecretsPayload.self, from: data) }
        catch { throw ComputeSecretStoreError.corruptSecretsFile(error.localizedDescription) }
        guard decoded.schemaVersion == ComputeSecretsPayload.currentSchemaVersion else {
            throw ComputeSecretStoreError.corruptSecretsFile("Unsupported schema version \(decoded.schemaVersion)")
        }
        return (decoded, stamp)
    }

    private static func validateAndNormalize(_ rawValue: String?, for key: ComputeSecretKey) throws -> String? {
        guard let trimmed = rawValue?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        if trimmed.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) { throw ComputeSecretStoreError.invalidSecretControlCharacters(key) }
        return trimmed
    }

    private static func mutateOnDisk(at url: URL, mutate: (inout ComputeSecretsPayload) -> Void) throws -> (payload: ComputeSecretsPayload, stamp: FileStamp?) {
        try AtomicFileStore.rejectIfSymlink(at: url)
        try ComputeInfraHelpers.ensurePrivateDirectory(url.deletingLastPathComponent())
        var payload = try readAndValidatePayload(at: url).payload
        mutate(&payload)
        if payload.isEmpty {
            try AtomicFileStore.rejectIfSymlink(at: url)
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
            return (ComputeSecretsPayload(), nil)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        try AtomicFileStore.writeAtomically(try encoder.encode(payload), to: url, permissions: 0o600)
        var post = stat()
        logger.debug("Persisted compute secrets atomically with 0600 permissions")
        return (payload, (lstat(url.path, &post) == 0) ? FileStamp(post) : nil)
    }
}

public enum ColabHistoryRedactionResult: Sendable, Equatable {
    case notFound, unchanged, redacted(replacements: Int)
}

public enum ColabHistoryRedactor {
    private static let logger = Logger(subsystem: "dev.himalaya.infra", category: "ColabHistoryRedactor")
    public static let defaultPlaceholder = "[REDACTED]"
    public static let minimumSecretLengthBytes = 4

    private struct CompiledRedactor: Sendable { let trie: ByteTrie; let placeholderBytes: [UInt8]; let placeholder: String }
    private struct TrieCacheState: Sendable { var entries: [String: CompiledRedactor] = [:]; var order: [String] = [] }
    private static let trieCache = OSAllocatedUnfairLock(initialState: TrieCacheState())

    public static func historyFileURL(homeDirectory: URL, sessionName: String) throws -> URL {
        try validateSessionName(sessionName)
        return homeDirectory.appendingPathComponent(".config/colab-cli/history/\(sessionName).jsonl", isDirectory: false).standardizedFileURL
    }

    public static func validateSessionName(_ sessionName: String) throws {
        let scalars = Array(sessionName.unicodeScalars)
        let isAN: (UnicodeScalar) -> Bool = { ($0 >= "a" && $0 <= "z") || ($0 >= "A" && $0 <= "Z") || ($0 >= "0" && $0 <= "9") }
        guard !scalars.isEmpty, scalars.count <= 63, isAN(scalars[0]),
              scalars.dropFirst().allSatisfy({ isAN($0) || $0 == "." || $0 == "_" || $0 == "-" }),
              !sessionName.contains("..") else { throw ComputeSecretStoreError.invalidSessionName(sessionName) }
    }

    public static func redactionVariants(for secrets: [String]) -> [String] {
        var unique = Set<String>()
        for secret in secrets where secret.utf8.count >= minimumSecretLengthBytes {
            let b64 = Data(secret.utf8).base64EncodedString()
            for form in (b64.isEmpty ? [secret] : [secret, b64]) {
                unique.insert(form)
                let rs = pythonReprInner(form, quote: "'"), rd = pythonReprInner(form, quote: "\"")
                unique.insert(rs); unique.insert(rd)
                var inputs = [form]
                if rs != form { inputs.append(rs) }
                if rd != form && rd != rs { inputs.append(rd) }
                for input in inputs {
                    let asciiModes = input.utf8.allSatisfy { $0 < 0x80 } ? [false] : [false, true]
                    let slashModes = input.utf8.contains(0x2F) ? [false, true] : [false]
                    var singles: [String] = []
                    for ea in asciiModes { for es in slashModes {
                        let s = jsonStringBody(input, ensureASCII: ea, escapeForwardSlashes: es)
                        if unique.insert(s).inserted { singles.append(s) }
                    } }
                    for s in singles {
                        let eaM = s.utf8.allSatisfy { $0 < 0x80 } ? [false] : [false, true]
                        let esM = s.utf8.contains(0x2F) ? [false, true] : [false]
                        for ea in eaM { for es in esM { unique.insert(jsonStringBody(s, ensureASCII: ea, escapeForwardSlashes: es)) } }
                    }
                }
            }
        }
        return unique.filter { !$0.isEmpty }.sorted { $0.utf8.count != $1.utf8.count ? $0.utf8.count > $1.utf8.count : $0 < $1 }
    }

    private static func compileRedactor(secrets: [String], placeholder: String) -> CompiledRedactor? {
        let filtered = secrets.filter { $0.utf8.count >= minimumSecretLengthBytes }
        guard !filtered.isEmpty else { return nil }
        var hasher = SHA256()
        hasher.update(data: Data(placeholder.utf8))
        for s in filtered { hasher.update(data: Data([0])); hasher.update(data: Data(s.utf8)) }
        let key = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        if let hit = trieCache.withLock({ $0.entries[key] }) { return hit }

        let variants = redactionVariants(for: filtered).filter { $0 != placeholder }
        guard !variants.isEmpty else { return nil }
        var trie = ByteTrie()
        for variant in variants {
            var v = variant; v.makeContiguousUTF8()
            v.utf8.withContiguousStorageIfAvailable { trie.insert($0) }
        }
        var ph = placeholder; ph.makeContiguousUTF8()
        let compiled = CompiledRedactor(trie: trie, placeholderBytes: Array(ph.utf8), placeholder: placeholder)
        trieCache.withLock { st in
            st.entries[key] = compiled
            st.order.removeAll { $0 == key }; st.order.append(key)
            while st.order.count > 16 { st.entries.removeValue(forKey: st.order.removeFirst()) }
        }
        return compiled
    }

    public static func redactText(_ text: String, secrets: [String], placeholder: String = defaultPlaceholder) -> (text: String, replacements: Int) {
        guard let compiled = compileRedactor(secrets: secrets, placeholder: placeholder) else { return (text, 0) }
        return redactText(text, compiled: compiled)
    }

    private static func redactText(_ text: String, compiled: CompiledRedactor) -> (text: String, replacements: Int) {
        guard !text.isEmpty else { return (text, 0) }
        var contiguous = text; contiguous.makeContiguousUTF8()
        return contiguous.utf8.withContiguousStorageIfAvailable { buf -> (String, Int) in
            let n = buf.count
            var out: [UInt8] = [], copyStart = 0, idx = 0, reps = 0
            while idx < n {
                let len = compiled.trie.longestMatchLength(in: buf, from: idx)
                if len > 0 {
                    if reps == 0 { out.reserveCapacity(n) }
                    if copyStart < idx { out.append(contentsOf: UnsafeBufferPointer(rebasing: buf[copyStart..<idx])) }
                    out.append(contentsOf: compiled.placeholderBytes)
                    reps += 1; idx += len; copyStart = idx
                } else { idx += 1 }
            }
            guard reps > 0 else { return (text, 0) }
            if copyStart < n { out.append(contentsOf: UnsafeBufferPointer(rebasing: buf[copyStart..<n])) }
            return (String(decoding: out, as: UTF8.self), reps)
        } ?? (text, 0)
    }

    @discardableResult
    public static func redact(fileURL: URL, secrets: [String], placeholder: String = defaultPlaceholder) throws -> ColabHistoryRedactionResult {
        try redactInternal(fileURL: fileURL, secrets: secrets, placeholder: placeholder, allowUserOwnedLeafSymlink: false)
    }

    public static func withGuaranteedRedaction<T: Sendable>(
        historyFileURL: URL, secrets: [String], onRedactionFailure: (@Sendable (any Error) -> Void)? = nil, operation: () async throws -> T
    ) async throws -> T {
        defer {
            do { _ = try redactInternal(fileURL: historyFileURL, secrets: secrets, placeholder: defaultPlaceholder, allowUserOwnedLeafSymlink: true) }
            catch {
                logger.error("CRITICAL: Failed redacting Colab CLI history at \(historyFileURL.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
                onRedactionFailure?(error)
            }
        }
        return try await operation()
    }

    @discardableResult
    public static func scrubAllHistoryFiles(homeDirectory: URL, secrets: [String], onRedactionFailure: (@Sendable (any Error) -> Void)? = nil) -> Int {
        guard let compiled = compileRedactor(secrets: secrets, placeholder: defaultPlaceholder) else { return 0 }
        let dir = homeDirectory.appendingPathComponent(".config/colab-cli/history", isDirectory: true).standardizedFileURL
        let uid = getuid()
        let resolvedDir: URL
        do {
            guard let d = try mapPathError({ try SafeUserPathResolver.resolveDirectory(dir, createMissingTail: false, expectedUID: uid) }) else { return 0 }
            resolvedDir = d
        } catch { logger.error("CRITICAL: Failed resolving Colab CLI history directory during startup scrub"); onRedactionFailure?(error); return 0 }
        let entries: [URL]
        do { entries = try FileManager.default.contentsOfDirectory(at: resolvedDir, includingPropertiesForKeys: nil, options: [.skipsSubdirectoryDescendants]) }
        catch { logger.error("CRITICAL: Failed listing Colab CLI history directory during startup scrub"); onRedactionFailure?(error); return 0 }

        var total = 0
        for entry in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) where entry.pathExtension == "jsonl" {
            var st = stat()
            if lstat(entry.path, &st) != 0 {
                if errno != ENOENT { onRedactionFailure?(AtomicFileStoreError.openFailed(errno, entry.path)) }
                continue
            }
            let mode = st.st_mode & S_IFMT
            if mode == S_IFLNK { continue }
            guard mode == S_IFREG else { onRedactionFailure?(AtomicFileStoreError.nonRegularFileRejected(entry.path)); continue }
            guard st.st_uid == uid else { onRedactionFailure?(AtomicFileStoreError.openFailed(EPERM, entry.path)); continue }
            do { if case .redacted(let r) = try redactRegularFile(at: entry, compiled: compiled) { total += r } }
            catch { logger.error("CRITICAL: Failed scrubbing Colab CLI history file \(entry.lastPathComponent, privacy: .public)"); onRedactionFailure?(error) }
        }
        return total
    }

    private static func redactInternal(fileURL: URL, secrets: [String], placeholder: String, allowUserOwnedLeafSymlink: Bool) throws -> ColabHistoryRedactionResult {
        guard let target = try mapPathError({
            try SafeUserPathResolver.resolveFile(fileURL, createMissingParents: false, requireExistingLeaf: true, requireLeafOwnedByUID: true, allowUserOwnedLeafSymlink: allowUserOwnedLeafSymlink)
        }) else { return .notFound }
        guard let compiled = compileRedactor(secrets: secrets, placeholder: placeholder) else {
            if chmod(target.path, 0o600) != 0 { throw AtomicFileStoreError.writeFailed(errno, target.path) }
            return .unchanged
        }
        return try redactRegularFile(at: target, compiled: compiled)
    }

    private static func redactRegularFile(at targetURL: URL, compiled: CompiledRedactor) throws -> ColabHistoryRedactionResult {
        let (scrubbed, reps) = redactText(String(decoding: try AtomicFileStore.readData(at: targetURL), as: UTF8.self), compiled: compiled)
        if reps == 0 {
            if chmod(targetURL.path, 0o600) != 0 { throw AtomicFileStoreError.writeFailed(errno, targetURL.path) }
            return .unchanged
        }
        try AtomicFileStore.writeAtomically(Data(scrubbed.utf8), to: targetURL, permissions: 0o600)
        return .redacted(replacements: reps)
    }

    private static func mapPathError<T>(_ body: () throws -> T) throws -> T {
        do { return try body() }
        catch let err as SafeUserPathError {
            switch err {
            case .symlinkRejected(let p): throw AtomicFileStoreError.symlinkRejected(p)
            case .nonRegularFile(let p): throw AtomicFileStoreError.nonRegularFileRejected(p)
            case .openFailed(let c, let p): throw AtomicFileStoreError.openFailed(c, p)
            case .invalidPath: throw AtomicFileStoreError.openFailed(EINVAL, "")
            }
        }
    }

    private struct ByteTrie: Sendable {
        private var rootChildren: [Int32] = Array(repeating: -1, count: 256)
        private var nodeEdges: [[(byte: UInt8, next: Int32)]] = [[]]
        private var isTerminal: [Bool] = [false]

        mutating func insert(_ utf8: UnsafeBufferPointer<UInt8>) {
            guard !utf8.isEmpty else { return }
            let f = Int(utf8[0])
            var cur = rootChildren[f]
            if cur == -1 { cur = Int32(nodeEdges.count); rootChildren[f] = cur; nodeEdges.append([]); isTerminal.append(false) }
            for i in 1..<utf8.count {
                let b = utf8[i], idx = Int(cur)
                if let e = nodeEdges[idx].first(where: { $0.byte == b }) { cur = e.next }
                else { let nxt = Int32(nodeEdges.count); nodeEdges[idx].append((b, nxt)); nodeEdges.append([]); isTerminal.append(false); cur = nxt }
            }
            isTerminal[Int(cur)] = true
        }

        @inline(__always)
        func longestMatchLength(in buf: UnsafeBufferPointer<UInt8>, from start: Int) -> Int {
            let count = buf.count
            guard start < count else { return 0 }
            var cur = rootChildren[Int(buf[start])]
            if cur == -1 { return 0 }
            var best = isTerminal[Int(cur)] ? 1 : 0, pos = start + 1
            while pos < count {
                let b = buf[pos]; var next: Int32 = -1
                for e in nodeEdges[Int(cur)] where e.byte == b { next = e.next; break }
                if next == -1 { break }
                cur = next; pos += 1
                if isTerminal[Int(cur)] { best = pos - start }
            }
            return best
        }
    }

    private static func pythonReprInner(_ input: String, quote: Character) -> String {
        var out = ""; out.reserveCapacity(input.count + 8)
        for s in input.unicodeScalars {
            switch s.value {
            case 0x5C: out.append("\\\\")
            case 0x27 where quote == "'": out.append("\\'")
            case 0x22 where quote == "\"": out.append("\\\"")
            case 0x09: out.append("\\t")
            case 0x0A: out.append("\\n")
            case 0x0D: out.append("\\r")
            case 0x00...0x1F, 0x7F: out.append(String(format: "\\x%02x", s.value))
            default: out.unicodeScalars.append(s)
            }
        }
        return out
    }

    private static func jsonStringBody(_ input: String, ensureASCII: Bool, escapeForwardSlashes: Bool) -> String {
        var out = ""; out.reserveCapacity(input.count + 8)
        for s in input.unicodeScalars {
            switch s.value {
            case 0x22: out.append("\\\"")
            case 0x5C: out.append("\\\\")
            case 0x2F where escapeForwardSlashes: out.append("\\/")
            case 0x08: out.append("\\b")
            case 0x0C: out.append("\\f")
            case 0x0A: out.append("\\n")
            case 0x0D: out.append("\\r")
            case 0x09: out.append("\\t")
            case 0x00...0x1F: out.append(String(format: "\\u%04x", s.value))
            default:
                if ensureASCII && s.value > 0x7E {
                    if s.value <= 0xFFFF { out.append(String(format: "\\u%04x", s.value)) }
                    else { let a = s.value - 0x10000; out.append(String(format: "\\u%04x\\u%04x", 0xD800 + (a >> 10), 0xDC00 + (a & 0x3FF))) }
                } else { out.unicodeScalars.append(s) }
            }
        }
        return out
    }
}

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
/// Uses `AtomicFileStore` (`O_NOFOLLOW`, symlink rejection, `fsync`, atomic `rename`) and
/// `FIFOPersistenceQueue` with zero Security.framework Keychain dependencies.
public final class ComputeSecretStore: Sendable {
    private static let logger = Logger(subsystem: "dev.himalaya.infra", category: "ComputeSecretStore")

    public let fileURL: URL
    private let persistenceQueue: FIFOPersistenceQueue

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

    /// Reads the current secrets payload synchronously.
    /// Fails closed on symlink or non-regular file traversal; returns an empty payload if absent.
    public func load() throws -> ComputeSecretsPayload {
        try AtomicFileStore.rejectIfSymlink(at: fileURL)
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return ComputeSecretsPayload()
        }
        let data = try AtomicFileStore.readData(at: fileURL)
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
        return decoded
    }

    /// Reads a single secret token value synchronously.
    public func token(for key: ComputeSecretKey) throws -> String? {
        try load().token(for: key)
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
    public func setToken(_ rawValue: String?, for key: ComputeSecretKey) async throws {
        let normalized = try Self.validateAndNormalize(rawValue, for: key)
        let targetURL = fileURL
        let resultBox = OSAllocatedUnfairLock<(any Error)?>(initialState: nil)

        persistenceQueue.enqueue {
            do {
                try Self.mutateOnDisk(at: targetURL) { payload in
                    payload.setToken(normalized, for: key)
                    payload.updatedAt = Date()
                }
            } catch {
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

        persistenceQueue.enqueue {
            do {
                try AtomicFileStore.rejectIfSymlink(at: targetURL)
                if FileManager.default.fileExists(atPath: targetURL.path) {
                    try FileManager.default.removeItem(at: targetURL)
                }
            } catch {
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
    ) throws {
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

        var payload: ComputeSecretsPayload
        if FileManager.default.fileExists(atPath: url.path) {
            let data = try AtomicFileStore.readData(at: url)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            payload = (try? decoder.decode(ComputeSecretsPayload.self, from: data)) ?? ComputeSecretsPayload()
        } else {
            payload = ComputeSecretsPayload()
        }

        mutate(&payload)

        if payload.isEmpty {
            try AtomicFileStore.rejectIfSymlink(at: url)
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
            return
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        let encoded = try encoder.encode(payload)
        try AtomicFileStore.writeAtomically(encoded, to: url, permissions: 0o600)
        logger.debug("Persisted compute secrets atomically with 0600 permissions")
    }
}

/// Outcome of redacting a `colab-cli` JSONL history file.
public enum ColabHistoryRedactionResult: Sendable, Equatable {
    case notFound
    case unchanged
    case redacted(replacements: Int)
}

/// Atomically rewrites `<HOME>/.config/colab-cli/history/<session>.jsonl` with `0o600` permissions,
/// scrubbing secrets across all 4 escaped representations:
/// 1. Raw secret literal
/// 2. Python `repr()` escaped forms (single- and double-quoted body variants)
/// 3. Single JSON-escaped forms (both raw and `repr()` bodies, ASCII & UTF-8)
/// 4. Double JSON-escaped forms (both raw and `repr()` bodies, ASCII & UTF-8)
public enum ColabHistoryRedactor {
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
    /// Secrets shorter than `minimumSecretLengthBytes` (4 UTF-8 bytes) are skipped so short tokens
    /// cannot corrupt JSONL structure or key names.
    public static func redactionVariants(for secrets: [String]) -> [String] {
        var unique = Set<String>()
        for secret in secrets {
            guard secret.utf8.count >= minimumSecretLengthBytes else { continue }
            unique.insert(secret)

            let reprSingle = pythonReprInner(secret, quote: "'")
            let reprDouble = pythonReprInner(secret, quote: "\"")
            let reprBodies = [reprSingle, reprDouble]
            for body in reprBodies {
                unique.insert(body)
            }

            let baseInputs = [secret, reprSingle, reprDouble]
            for input in baseInputs {
                let singleUTF8 = jsonStringBody(input, ensureASCII: false)
                let singleASCII = jsonStringBody(input, ensureASCII: true)
                unique.insert(singleUTF8)
                unique.insert(singleASCII)

                unique.insert(jsonStringBody(singleUTF8, ensureASCII: false))
                unique.insert(jsonStringBody(singleUTF8, ensureASCII: true))
                unique.insert(jsonStringBody(singleASCII, ensureASCII: false))
                unique.insert(jsonStringBody(singleASCII, ensureASCII: true))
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

    /// Scrubs all 4 secret forms from an in-memory string and returns the scrubbed text and replacement count.
    public static func redactText(
        _ text: String,
        secrets: [String],
        placeholder: String = defaultPlaceholder
    ) -> (text: String, replacements: Int) {
        let variants = redactionVariants(for: secrets)
        guard !variants.isEmpty, !text.isEmpty else {
            return (text, 0)
        }

        var current = text
        var totalReplacements = 0
        for variant in variants {
            guard variant != placeholder else { continue }
            var countInPass = 0
            var searchStart = current.startIndex
            while let range = current.range(of: variant, range: searchStart..<current.endIndex) {
                current.replaceSubrange(range, with: placeholder)
                countInPass += 1
                searchStart = current.index(range.lowerBound, offsetBy: placeholder.count)
            }
            totalReplacements += countInPass
        }
        return (current, totalReplacements)
    }

    /// Atomically rewrites `fileURL` (`0o600`, symlink-rejected) scrubbing all 4 secret representations.
    /// Designed to be called synchronously in `defer` across success, failure, and cancellation paths.
    @discardableResult
    public static func redact(
        fileURL: URL,
        secrets: [String],
        placeholder: String = defaultPlaceholder
    ) throws -> ColabHistoryRedactionResult {
        try AtomicFileStore.rejectIfSymlink(at: fileURL)
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return .notFound
        }

        let rawData = try AtomicFileStore.readData(at: fileURL)
        let originalText = String(decoding: rawData, as: UTF8.self)
        let (scrubbedText, replacements) = redactText(
            originalText,
            secrets: secrets,
            placeholder: placeholder
        )

        if replacements == 0 {
            // Still tighten file permissions to 0o600 if present and non-symlink.
            if chmod(fileURL.path, 0o600) != 0 {
                throw AtomicFileStoreError.writeFailed(errno, fileURL.path)
            }
            return .unchanged
        }

        try AtomicFileStore.writeAtomically(
            Data(scrubbedText.utf8),
            to: fileURL,
            permissions: 0o600
        )
        return .redacted(replacements: replacements)
    }

    /// Executes `operation` and guarantees history redaction on success, thrown error, OR Task cancellation.
    public static func withGuaranteedRedaction<T: Sendable>(
        historyFileURL: URL,
        secrets: [String],
        operation: () async throws -> T
    ) async throws -> T {
        defer {
            _ = try? redact(fileURL: historyFileURL, secrets: secrets)
        }
        return try await operation()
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

    private static func jsonStringBody(_ input: String, ensureASCII: Bool) -> String {
        var out = String()
        out.reserveCapacity(input.count + 8)
        for scalar in input.unicodeScalars {
            switch scalar.value {
            case 0x22: // "
                out.append("\\\"")
            case 0x5C: // \
                out.append("\\\\")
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

public import Foundation
import Darwin
import os

public enum AtomicFileStoreError: Error, Sendable, Equatable, LocalizedError {
    case symlinkRejected(String)
    case nonRegularFileRejected(String)
    case openFailed(Int32, String)
    case writeFailed(Int32, String)
    case renameFailed(Int32, String)

    public var errorDescription: String? {
        switch self {
        case .symlinkRejected(let path): return "Refused symlink at \(path)"
        case .nonRegularFileRejected(let path): return "Refused non-regular file at \(path)"
        case .openFailed(let code, let path): return "Open failed (\(code)) at \(path)"
        case .writeFailed(let code, let path): return "Write failed (\(code)) at \(path)"
        case .renameFailed(let code, let path): return "Rename failed (\(code)) at \(path)"
        }
    }
}

/// Hardened file I/O with recursive ancestor symlink rejection, FIFO/special-file rejection,
/// 0600 permissions, fsync, and atomic rename.
public enum AtomicFileStore {
    /// Immutable macOS root-volume system symlinks (`/var -> private/var`, `/tmp -> private/tmp`, `/etc -> private/etc`).
    private static let allowedRootSystemSymlinks: [String: String] = [
        "/var": "private/var",
        "/tmp": "private/tmp",
        "/etc": "private/etc"
    ]

    public static func rejectIfSymlink(at url: URL) throws {
        let homePath = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
        var current = url.standardizedFileURL

        while true {
            let path = current.path
            var st = stat()
            if lstat(path, &st) == 0 {
                if (st.st_mode & S_IFMT) == S_IFLNK {
                    if isAllowedRootSystemSymlink(path: path, statInfo: st) {
                        break
                    }
                    throw AtomicFileStoreError.symlinkRejected(path)
                }
            }

            if path == "/" || path == homePath || path.isEmpty {
                break
            }
            let parent = current.deletingLastPathComponent().standardizedFileURL
            if parent.path == path {
                break
            }
            current = parent
        }
    }

    private static func isAllowedRootSystemSymlink(path: String, statInfo: stat) -> Bool {
        guard statInfo.st_uid == 0,
              let expectedTarget = allowedRootSystemSymlinks[path]
        else {
            return false
        }
        var buf = [CChar](repeating: 0, count: Int(PATH_MAX))
        let len = readlink(path, &buf, buf.count - 1)
        guard len > 0 else { return false }
        let bytes = buf.prefix(len).map { UInt8(bitPattern: $0) }
        guard let target = String(bytes: bytes, encoding: .utf8) else { return false }
        return target == expectedTarget
    }

    public static func readData(at url: URL) throws -> Data {
        try rejectIfSymlink(at: url)
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else {
            let err = errno
            if err == ELOOP {
                throw AtomicFileStoreError.symlinkRejected(url.path)
            }
            throw AtomicFileStoreError.openFailed(err, url.path)
        }
        defer { _ = close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0 else {
            throw AtomicFileStoreError.openFailed(errno, url.path)
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw AtomicFileStoreError.nonRegularFileRejected(url.path)
        }

        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while true {
            let n = read(fd, &buffer, buffer.count)
            if n < 0 {
                if errno == EINTR { continue }
                throw AtomicFileStoreError.openFailed(errno, url.path)
            }
            if n == 0 { break }
            data.append(buffer, count: n)
        }
        return data
    }

    public static func writeAtomically(
        _ data: Data,
        to url: URL,
        permissions: mode_t = 0o600
    ) throws {
        try rejectIfSymlink(at: url)
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try rejectIfSymlink(at: dir)
        try rejectIfSymlink(at: url)

        let tempName = ".\(url.lastPathComponent).tmp.\(UUID().uuidString)"
        let tempURL = dir.appendingPathComponent(tempName, isDirectory: false)

        let fd = open(tempURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, permissions)
        guard fd >= 0 else {
            throw AtomicFileStoreError.openFailed(errno, tempURL.path)
        }

        var succeeded = false
        defer {
            _ = close(fd)
            if !succeeded {
                _ = unlink(tempURL.path)
            }
        }

        _ = fchmod(fd, permissions)

        try data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var offset = 0
            while offset < rawBuf.count {
                let n = write(fd, base.advanced(by: offset), rawBuf.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw AtomicFileStoreError.writeFailed(errno, tempURL.path)
                }
                offset += n
            }
        }

        if fsync(fd) != 0 {
            throw AtomicFileStoreError.writeFailed(errno, tempURL.path)
        }

        // Re-check destination is not a symlink right before rename
        try rejectIfSymlink(at: url)
        if rename(tempURL.path, url.path) != 0 {
            throw AtomicFileStoreError.renameFailed(errno, url.path)
        }
        succeeded = true
    }

    public static func readJSON<T: Decodable>(_ type: T.Type, from url: URL) throws -> T {
        let data = try readData(at: url)
        return try JSONDecoder().decode(T.self, from: data)
    }

    public static func writeJSON<T: Encodable>(_ value: T, to url: URL, permissions: mode_t = 0o600) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(value)
        try writeAtomically(data, to: url, permissions: permissions)
    }
}

/// Serial FIFO persistence queue ensuring rapid edits are persisted strictly in order without races.
public final class FIFOPersistenceQueue: Sendable {
    private let queue: DispatchQueue
    private let pendingWorkCount = OSAllocatedUnfairLock<Int>(initialState: 0)

    /// Returns `true` while any enqueued persistence block is still pending or executing.
    public var hasPendingWork: Bool {
        pendingWorkCount.withLock { $0 > 0 }
    }

    public init(label: String = "dev.himalaya.persistence.fifo") {
        self.queue = DispatchQueue(label: label, qos: .utility)
    }

    public func enqueue(_ work: @escaping @Sendable () -> Void) {
        pendingWorkCount.withLock { $0 += 1 }
        queue.async { [pendingWorkCount] in
            defer {
                pendingWorkCount.withLock { $0 = max(0, $0 - 1) }
            }
            work()
        }
    }

    public func flush() async {
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume()
            }
        }
    }

    /// Synchronously drains queued work up to `timeoutMs` (used exclusively on app termination
    /// to prevent queued log/state writes from being dropped right before `exit(0)`).
    @discardableResult
    public func flushSynchronously(timeoutMs: Int) -> Bool {
        guard hasPendingWork else { return true }
        let sem = DispatchSemaphore(value: 0)
        queue.async {
            sem.signal()
        }
        return sem.wait(timeout: .now() + .milliseconds(max(1, timeoutMs))) == .success
    }
}

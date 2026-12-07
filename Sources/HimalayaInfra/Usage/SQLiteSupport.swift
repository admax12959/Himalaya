internal import Foundation
internal import Darwin
internal import SQLite3

internal enum SQLiteSupport {
    static let transientDestructor = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    enum OpenError: Error { case busy, sqlite(code: Int32, message: String) }

    struct FileStatSnapshot: Equatable, Sendable {
        let inode: UInt64, mtimeNs: Int64, ctimeNs: Int64, size: Int64
    }

    enum LStatOutcome {
        case missing, directory, rejectedSymlink, regular(FileStatSnapshot), rejectedNonRegular(mode_t), error(Int32)
    }

    static func makeImmutableReadOnlyURI(forPath path: String) -> String {
        var escaped = ""
        escaped.reserveCapacity(path.count + 16)
        for ch in path {
            switch ch {
            case "%": escaped.append("%25")
            case "?": escaped.append("%3f")
            case "#": escaped.append("%23")
            default: escaped.append(ch)
            }
        }
        return "file:\(escaped)?mode=ro&immutable=1"
    }

    static func isBusyOrLocked(_ code: Int32) -> Bool {
        let p = code & 0xFF
        return p == SQLITE_BUSY || p == SQLITE_LOCKED
    }

    static func errorMessage(on handle: OpaquePointer?, code: Int32) -> String {
        if let handle, let cStr = sqlite3_errmsg(handle) { return "\(String(cString: cStr)) (code \(code))" }
        return "SQLite error \(code)"
    }

    static func openHandle(
        path: String, flags: Int32, immutable: Bool = false, busyTimeoutMs: Int32? = nil, maxLengthLimit: Int32? = nil
    ) -> Result<OpaquePointer, OpenError> {
        var db: OpaquePointer?
        let target = immutable ? makeImmutableReadOnlyURI(forPath: path) : path
        let rc = sqlite3_open_v2(target, &db, immutable ? (flags | SQLITE_OPEN_URI) : flags, nil)
        guard rc == SQLITE_OK, let handle = db else {
            let msg = db.flatMap { sqlite3_errmsg($0) }.map { String(cString: $0) } ?? "sqlite3_open_v2(\(rc))"
            if let db { _ = sqlite3_close_v2(db) }
            return isBusyOrLocked(rc) ? .failure(.busy) : .failure(.sqlite(code: rc, message: msg))
        }
        if !immutable, let busyTimeoutMs { _ = sqlite3_busy_timeout(handle, busyTimeoutMs) }
        if let maxLengthLimit { _ = sqlite3_limit(handle, SQLITE_LIMIT_LENGTH, maxLengthLimit) }
        return .success(handle)
    }

    static func bindText(_ stmt: OpaquePointer, index: Int32, value: String) -> Int32 {
        var copy = value
        return copy.withUTF8 { utf8 in
            if utf8.isEmpty { return sqlite3_bind_text(stmt, index, "", 0, transientDestructor) }
            return utf8.withMemoryRebound(to: CChar.self) {
                sqlite3_bind_text(stmt, index, $0.baseAddress, Int32(utf8.count), transientDestructor)
            }
        }
    }

    static func bindOptionalText(_ stmt: OpaquePointer, index: Int32, value: String?) -> Int32 {
        value.map { bindText(stmt, index: index, value: $0) } ?? sqlite3_bind_null(stmt, index)
    }

    static func bindOptionalInt64(_ stmt: OpaquePointer, index: Int32, value: Int64?) -> Int32 {
        value.map { sqlite3_bind_int64(stmt, index, $0) } ?? sqlite3_bind_null(stmt, index)
    }

    static func bindBlob(_ stmt: OpaquePointer, index: Int32, data: Data) -> Int32 {
        if data.isEmpty { return sqlite3_bind_blob(stmt, index, "", 0, transientDestructor) }
        return data.withUnsafeBytes {
            sqlite3_bind_blob64(stmt, index, $0.baseAddress, sqlite3_uint64($0.count), transientDestructor)
        }
    }

    static func columnText(_ stmt: OpaquePointer, index: Int32) -> String? {
        guard sqlite3_column_type(stmt, index) == SQLITE_TEXT, let cStr = sqlite3_column_text(stmt, index) else { return nil }
        let n = Int(sqlite3_column_bytes(stmt, index))
        return n == 0 ? "" : String(decoding: UnsafeBufferPointer(start: cStr, count: n), as: UTF8.self)
    }

    static func columnBlobData(_ stmt: OpaquePointer, index: Int32) -> Data? {
        guard sqlite3_column_type(stmt, index) == SQLITE_BLOB else { return nil }
        let n = Int(sqlite3_column_bytes(stmt, index))
        if n == 0 { return Data() }
        return sqlite3_column_blob(stmt, index).map { Data(bytes: $0, count: n) }
    }

    static func lstatPath(_ path: String) -> LStatOutcome {
        var st = stat()
        if lstat(path, &st) != 0 {
            let err = errno
            return (err == ENOENT || err == ENOTDIR) ? .missing : .error(err)
        }
        switch st.st_mode & S_IFMT {
        case S_IFREG: return .regular(makeStatSnapshot(st))
        case S_IFDIR: return .directory
        case S_IFLNK: return .rejectedSymlink
        default: return .rejectedNonRegular(st.st_mode & S_IFMT)
        }
    }

    static func makeStatSnapshot(_ st: stat) -> FileStatSnapshot {
        FileStatSnapshot(
            inode: UInt64(st.st_ino),
            mtimeNs: timespecToNanoseconds(st.st_mtimespec),
            ctimeNs: timespecToNanoseconds(st.st_ctimespec),
            size: Int64(st.st_size)
        )
    }

    static func timespecToNanoseconds(_ ts: timespec) -> Int64 {
        let sec = Int64(ts.tv_sec)
        let (secNs, mulOverflow) = sec.multipliedReportingOverflow(by: 1_000_000_000)
        if mulOverflow { return sec >= 0 ? Int64.max : Int64.min }
        let (sum, addOverflow) = secNs.addingReportingOverflow(Int64(ts.tv_nsec))
        return addOverflow ? (sec >= 0 ? Int64.max : Int64.min) : sum
    }
}

import Foundation
import HimalayaCore
import Darwin
import os

// MARK: - Cancellable FIFO Async Mutex & Keyed Mutex

final class CancellableAsyncMutex: @unchecked Sendable {
    private final class Waiter: Sendable {
        let id = UUID()
        private struct State { var continuation: CheckedContinuation<Void, any Error>?; var settled = false }
        private let state = OSAllocatedUnfairLock(initialState: State())

        func install(_ continuation: CheckedContinuation<Void, any Error>, respectCancellation: Bool) -> Bool {
            state.withLock { st in
                if st.settled || (respectCancellation && Task.isCancelled) { st.settled = true; return false }
                st.continuation = continuation; return true
            }
        }

        private func takeContinuation() -> CheckedContinuation<Void, any Error>? {
            state.withLock { st in
                guard !st.settled else { return nil }
                st.settled = true; let c = st.continuation; st.continuation = nil; return c
            }
        }

        func resumeGranted() -> Bool {
            guard let c = takeContinuation() else { return false }
            c.resume(); return true
        }

        func cancel() { takeContinuation()?.resume(throwing: CancellationError()) }
    }

    private struct LockState { var locked = false; var waiters: [Waiter] = [] }
    private let state = OSAllocatedUnfairLock(initialState: LockState())

    private func enqueueOrLock() -> Waiter? {
        state.withLock { st in
            if !st.locked { st.locked = true; return nil }
            let w = Waiter(); st.waiters.append(w); return w
        }
    }

    func acquire() async throws {
        try Task.checkCancellation()
        guard let waiter = enqueueOrLock() else { return }
        do {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, any Error>) in
                    if !waiter.install(c, respectCancellation: true) { c.resume(throwing: CancellationError()) }
                }
            } onCancel: { waiter.cancel() }
        } catch {
            state.withLock { $0.waiters.removeAll { $0.id == waiter.id } }
            throw error
        }
    }

    func acquireIgnoringCancellation() async {
        guard let waiter = enqueueOrLock() else { return }
        _ = try? await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, any Error>) in
            if !waiter.install(c, respectCancellation: false) { c.resume() }
        }
    }

    func release() {
        while true {
            let next: Waiter? = state.withLock { st in
                if !st.waiters.isEmpty { return st.waiters.removeFirst() }
                st.locked = false; return nil
            }
            guard let next else { return }
            if next.resumeGranted() { return }
        }
    }

    func withLock<T: Sendable>(isolation: isolated (any Actor)? = #isolation, _ body: () async throws -> T) async throws -> T {
        try await acquire(); defer { release() }; try Task.checkCancellation(); return try await body()
    }

    func withLockIgnoringCancellation<T: Sendable>(isolation: isolated (any Actor)? = #isolation, _ body: () async -> T) async -> T {
        await acquireIgnoringCancellation(); defer { release() }; return await body()
    }
}

final class KeyedAsyncMutex<Key: Hashable & Sendable>: @unchecked Sendable {
    private struct Entry { let mutex = CancellableAsyncMutex(); var refCount = 0 }
    private let table = OSAllocatedUnfairLock(initialState: [Key: Entry]())

    func withLock<T: Sendable>(for key: Key, isolation: isolated (any Actor)? = #isolation, _ body: () async throws -> T) async throws -> T {
        let mutex = table.withLock { map -> CancellableAsyncMutex in
            var e = map[key] ?? Entry(); e.refCount += 1; map[key] = e; return e.mutex
        }
        defer {
            table.withLock { map in
                guard var e = map[key] else { return }
                e.refCount -= 1
                if e.refCount <= 0 { map.removeValue(forKey: key) } else { map[key] = e }
            }
        }
        return try await mutex.withLock(isolation: isolation, body)
    }
}

// MARK: - One-Shot Timed Event Waiter

final class OneShotTimedEventWaiter<Value: Sendable>: @unchecked Sendable {
    private struct State { var settled: Result<Value, any Error>?; var waiter: CheckedContinuation<Value, any Error>? }
    private let state = OSAllocatedUnfairLock(initialState: State())

    private func settle(_ result: Result<Value, any Error>) {
        let cont: CheckedContinuation<Value, any Error>? = state.withLock { st in
            guard st.settled == nil else { return nil }
            st.settled = result; let w = st.waiter; st.waiter = nil; return w
        }
        cont?.resume(with: result)
    }

    func succeed(_ value: Value) { settle(.success(value)) }
    func fail(_ error: any Error) { settle(.failure(error)) }

    func cancelPending(with error: any Error) {
        let cont: CheckedContinuation<Value, any Error>? = state.withLock { st in let w = st.waiter; st.waiter = nil; return w }
        cont?.resume(throwing: error)
    }

    func wait(timeout: Duration, timeoutError: @escaping @Sendable () -> any Error, cancelError: @escaping @Sendable () -> any Error) async throws -> Value {
        try await withThrowingTaskGroup(of: Value.self) { group in
            group.addTask { [self] in
                try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { cont in
                        let immediate: Result<Value, any Error>? = self.state.withLock { st in
                            if Task.isCancelled { return .failure(cancelError()) }
                            if let s = st.settled { return s }
                            st.waiter = cont; return nil
                        }
                        if let immediate { cont.resume(with: immediate) }
                    }
                } onCancel: { self.cancelPending(with: cancelError()) }
            }
            group.addTask { try await Task.sleep(for: timeout); throw timeoutError() }
            guard let first = try await group.next() else { throw timeoutError() }
            group.cancelAll()
            self.cancelPending(with: timeoutError())
            return first
        }
    }
}

// MARK: - User-UID Safe Path Resolver

enum SafeUserPathError: Error, Sendable {
    case symlinkRejected(String)
    case nonRegularFile(String)
    case openFailed(Int32, String)
    case invalidPath
}

enum SafeUserPathResolver {
    static func resolveRealPath(_ path: String) -> String? {
        guard let ptr = realpath(path, nil) else { return nil }
        defer { free(ptr) }
        return String(cString: ptr)
    }

    static func isAllowedSystemRootSymlink(path: String, statInfo: stat) -> Bool {
        statInfo.st_uid == 0 && (path == "/var" || path == "/tmp" || path == "/etc")
    }

    static func resolveDirectory(_ dirURL: URL, createMissingTail: Bool, expectedUID: uid_t = getuid()) throws -> URL? {
        let comps = dirURL.standardizedFileURL.pathComponents
        guard !comps.isEmpty else {
            if createMissingTail { throw SafeUserPathError.invalidPath }
            return nil
        }
        var cur = URL(fileURLWithPath: "/", isDirectory: true)
        for idx in comps.indices where comps[idx] != "/" {
            let next = cur.appendingPathComponent(comps[idx], isDirectory: true)
            var st = stat()
            if lstat(next.path, &st) != 0 {
                if errno == ENOENT {
                    guard createMissingTail else { return nil }
                    return comps[idx...].filter { $0 != "/" }.reduce(cur) { $0.appendingPathComponent($1, isDirectory: true) }
                }
                throw SafeUserPathError.openFailed(errno, next.path)
            }
            let fmt = st.st_mode & S_IFMT
            if fmt == S_IFLNK {
                if isAllowedSystemRootSymlink(path: next.path, statInfo: st) {
                    guard let realSys = resolveRealPath(next.path) else { throw SafeUserPathError.symlinkRejected(next.path) }
                    cur = URL(fileURLWithPath: realSys, isDirectory: true)
                } else {
                    guard st.st_uid == expectedUID, let realDir = resolveRealPath(next.path) else { throw SafeUserPathError.symlinkRejected(next.path) }
                    var realSt = stat()
                    guard lstat(realDir, &realSt) == 0, (realSt.st_mode & S_IFMT) == S_IFDIR, realSt.st_uid == expectedUID else { throw SafeUserPathError.symlinkRejected(next.path) }
                    let resolved = URL(fileURLWithPath: realDir, isDirectory: true)
                    do { try AtomicFileStore.rejectIfSymlink(at: resolved) } catch { throw SafeUserPathError.symlinkRejected(next.path) }
                    cur = resolved
                }
            } else if fmt == S_IFDIR { cur = next }
            else { throw SafeUserPathError.nonRegularFile(next.path) }
        }
        do { try AtomicFileStore.rejectIfSymlink(at: cur) } catch { throw SafeUserPathError.symlinkRejected(cur.path) }
        return cur
    }

    static func resolveFile(
        _ fileURL: URL, createMissingParents: Bool, requireExistingLeaf: Bool,
        requireLeafOwnedByUID: Bool = false, allowUserOwnedLeafSymlink: Bool = false, expectedUID: uid_t = getuid()
    ) throws -> URL? {
        let std = fileURL.standardizedFileURL
        guard let parent = try resolveDirectory(std.deletingLastPathComponent(), createMissingTail: createMissingParents, expectedUID: expectedUID) else { return nil }
        let leaf = parent.appendingPathComponent(std.lastPathComponent, isDirectory: false)
        var st = stat()
        if lstat(leaf.path, &st) != 0 {
            if errno == ENOENT { return requireExistingLeaf ? nil : leaf }
            throw SafeUserPathError.openFailed(errno, leaf.path)
        }
        let fmt = st.st_mode & S_IFMT
        if fmt == S_IFLNK {
            guard allowUserOwnedLeafSymlink, st.st_uid == expectedUID, let realLeaf = resolveRealPath(leaf.path) else { throw SafeUserPathError.symlinkRejected(std.path) }
            var tSt = stat()
            guard lstat(realLeaf, &tSt) == 0, (tSt.st_mode & S_IFMT) == S_IFREG, tSt.st_uid == expectedUID else { throw SafeUserPathError.symlinkRejected(std.path) }
            let realURL = URL(fileURLWithPath: realLeaf, isDirectory: false)
            do { try AtomicFileStore.rejectIfSymlink(at: realURL) } catch { throw SafeUserPathError.symlinkRejected(std.path) }
            return realURL
        }
        guard fmt == S_IFREG else { throw SafeUserPathError.nonRegularFile(leaf.path) }
        if requireLeafOwnedByUID && st.st_uid != expectedUID { throw SafeUserPathError.openFailed(EPERM, leaf.path) }
        return leaf
    }
}

// MARK: - Shared Subprocess, Env, Banner & Precompiled Regex Helpers

enum ComputeInfraHelpers {
    private static let httpStatusRegexes: [String: NSRegularExpression] = {
        Dictionary(uniqueKeysWithValues: ["400", "401", "403", "404", "412", "429", "500", "502", "503", "504"].compactMap { c in
            (try? NSRegularExpression(pattern: "(?<!:)\\b\(c)\\b")).map { (c, $0) }
        })
    }()

    static func matchesHTTPStatusCode(_ text: String, code: String) -> Bool {
        if let rx = httpStatusRegexes[code] {
            return rx.firstMatch(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text)) != nil
        }
        return text.range(of: "(?<!:)\\b\(code)\\b", options: .regularExpression) != nil
    }

    /// Tightened 404 detector requiring explicit HTTP/Colab/session context so bare numbers (e.g. PID 404, byte count 404)
    /// are never misclassified as `.sessionLost404`.
    static func matchesContextualColab404(_ lowerText: String) -> Bool {
        if lowerText.contains("appears to be lost")
            || lowerText.contains("404/401")
            || lowerText.contains("no such session")
            || lowerText.contains("not_found")
            || lowerText.contains("runtime disconnected")
            || lowerText.contains("runtime has been disconnected")
        {
            return true
        }
        let hasContextualLine = lowerText.components(separatedBy: .newlines).contains { line in
            if line.contains("identity file") || line.contains("command not found") { return false }
            let hasContext = line.contains("http") || line.contains("status") || line.contains("colab")
                || line.contains("/tun/m/") || line.contains("session") || line.contains("endpoint")
                || line.contains("assignment") || line.contains("runtime") || line.contains("client error")
            guard hasContext else { return false }
            return matchesHTTPStatusCode(line, code: "404") || line.contains("not found")
        }
        return hasContextualLine
    }

    /// Non-blocking TCP reachability preflight (IPv4/IPv6/hostname) with bounded `poll` timeout.
    static func isTCPPortReachable(host: String, port: Int, timeoutMs: Int32 = 500) -> Bool {
        guard (1...65_535).contains(port) else { return false }
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetHost = trimmedHost.isEmpty ? "127.0.0.1" : trimmedHost
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(targetHost, "\(port)", &hints, &res) == 0, let firstAddr = res else { return false }
        defer { freeaddrinfo(firstAddr) }

        let boundedTimeout = max(50, timeoutMs)
        var cursor: UnsafeMutablePointer<addrinfo>? = firstAddr
        while let addrPtr = cursor {
            let ai = addrPtr.pointee
            let fd = Darwin.socket(ai.ai_family, ai.ai_socktype, ai.ai_protocol)
            if fd >= 0 {
                defer { Darwin.close(fd) }
                let flags = fcntl(fd, F_GETFL, 0)
                if flags >= 0 { _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK) }
                let rc = Darwin.connect(fd, ai.ai_addr, ai.ai_addrlen)
                if rc == 0 { return true }
                if errno == EINPROGRESS {
                    var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                    if Darwin.poll(&pfd, 1, boundedTimeout) > 0, (pfd.revents & Int16(POLLOUT)) != 0 {
                        var soError: Int32 = 0
                        var len = socklen_t(MemoryLayout<Int32>.size)
                        if getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &len) == 0 && soError == 0 {
                            return true
                        }
                    }
                }
            }
            cursor = ai.ai_next
        }
        return false
    }

    static func stripColabBannerLines(_ raw: String, keepPipedSessionRows: Bool = false) -> String {
        raw.components(separatedBy: .newlines).filter { line in
            let t = line.trimmingCharacters(in: .whitespacesAndNewlines)
            return (keepPipedSessionRows && t.contains("|")) || !t.lowercased().hasPrefix("[colab]")
        }.joined(separator: "\n")
    }

    static func validateToolchainForNetwork(_ toolchain: ColabToolchainSnapshot, proxyConfig: ProxyConfig) throws -> (colabURL: URL, cliPythonURL: URL) {
        do { try ColabToolchainResolver.validate(snapshot: toolchain, for: proxyConfig) }
        catch let err as ColabToolchainValidationError {
            throw err == .missingColabCLI || { if case .missingCLIPython = err { return true }; return false }()
                ? ComputeBackendError.toolchainMissing : .socks5MissingPySocks
        }
        guard let c = toolchain.colabExecutableURL, let p = toolchain.cliPythonURL else { throw ComputeBackendError.toolchainMissing }
        return (c, p)
    }

    static func buildSanitizedEnvironment(
        proxyConfig: ProxyConfig, baseEnvironment: [String: String], homeDirectoryURL: URL,
        certifiBundlePath: String? = nil, extraEnv: [String: String] = [:]
    ) throws -> [String: String] {
        let proxyEnv: [String: String]
        do { proxyEnv = try DirectOriginalEngine.buildProxyEnvironment(config: proxyConfig) }
        catch { throw ComputeBackendError.proxyOffline }
        var merged = DirectOriginalEngine.applyEnvironment(proxyEnv, for: proxyConfig, to: baseEnvironment)
        merged["HOME"] = homeDirectoryURL.path
        let curSSL = merged["SSL_CERT_FILE"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if curSSL.isEmpty, let c = certifiBundlePath?.trimmingCharacters(in: .whitespacesAndNewlines), !c.isEmpty { merged["SSL_CERT_FILE"] = c }
        for (k, v) in extraEnv { merged[k] = v }
        return merged
    }

    static func waitForExit(_ process: StreamingProcessSession, timeout: Duration, timeoutError: @escaping @Sendable () -> any Error) async throws -> StreamingProcessExitResult {
        try await withThrowingTaskGroup(of: StreamingProcessExitResult.self) { group in
            group.addTask { await process.waitUntilExited() }
            group.addTask { try await Task.sleep(for: timeout); throw timeoutError() }
            guard let res = try await group.next() else { throw timeoutError() }
            group.cancelAll()
            return res
        }
    }

    static func ensurePrivateDirectory(_ dir: URL) throws {
        try AtomicFileStore.rejectIfSymlink(at: dir)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try AtomicFileStore.rejectIfSymlink(at: dir)
        if chmod(dir.path, 0o700) != 0 { throw AtomicFileStoreError.writeFailed(errno, dir.path) }
    }
}

public import Foundation
import Darwin
public import HimalayaCore
import os

public enum InterposeTelemetryTokenStore {
    private static let lock = NSLock()

    /// Loads a persisted 64-bit telemetry session token (`0600`), or atomically creates one by writing & `fsync`ing
    /// a `0600` temp file before publishing via `link(2)`. Concurrent callers across threads/processes never observe
    /// a 0-byte file and always converge on the exact same token.
    public static func loadOrCreate(at url: URL) throws -> UInt64 {
        lock.lock()
        defer { lock.unlock() }

        let standardized = url.standardizedFileURL
        try AtomicFileStore.rejectIfSymlink(at: standardized)

        let parent = standardized.deletingLastPathComponent().standardizedFileURL
        try AtomicFileStore.rejectIfSymlink(at: parent)
        try FileManager.default.createDirectory(
            at: parent,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        var parentStat = stat()
        guard lstat(parent.path, &parentStat) == 0,
              (parentStat.st_mode & S_IFMT) == S_IFDIR,
              parentStat.st_uid == geteuid()
        else {
            throw AtomicFileStoreError.openFailed(EACCES, parent.path)
        }
        if (parentStat.st_mode & 0o077) != 0 {
            guard chmod(parent.path, 0o700) == 0 else {
                throw AtomicFileStoreError.writeFailed(errno, parent.path)
            }
        }

        if let existing = try readExistingOwnedToken(at: standardized) {
            return existing
        }

        // Self-heal empty/corrupt owned regular file left behind by an interrupted prior process
        var staleStat = stat()
        if lstat(standardized.path, &staleStat) == 0 {
            guard (staleStat.st_mode & S_IFMT) == S_IFREG,
                  staleStat.st_uid == geteuid()
            else {
                throw AtomicFileStoreError.nonRegularFileRejected(standardized.path)
            }
            _ = unlink(standardized.path)
        }

        var rng = SystemRandomNumberGenerator()
        var token: UInt64 = 0
        while token == 0 {
            token = rng.next()
        }
        let payload = Array((ProxyEnvCodec.formatTelemetryToken(token) + "\n").utf8)

        let tempURL = parent.appendingPathComponent(
            ".tok-\(getpid())-\(UInt32.random(in: 1...UInt32.max))",
            isDirectory: false
        )
        let fd = open(tempURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            throw AtomicFileStoreError.openFailed(errno, tempURL.path)
        }
        defer {
            _ = unlink(tempURL.path)
        }

        var written = 0
        while written < payload.count {
            let n = payload.withUnsafeBytes { raw in
                write(fd, raw.baseAddress!.advanced(by: written), payload.count - written)
            }
            if n < 0 {
                if errno == EINTR { continue }
                let err = errno
                _ = close(fd)
                throw AtomicFileStoreError.writeFailed(err, tempURL.path)
            }
            written += n
        }
        guard fchmod(fd, 0o600) == 0 else {
            let err = errno
            _ = close(fd)
            throw AtomicFileStoreError.writeFailed(err, tempURL.path)
        }
        _ = fsync(fd)
        _ = close(fd)

        if link(tempURL.path, standardized.path) != 0 {
            let linkErr = errno
            if linkErr == EEXIST, let raced = try readExistingOwnedToken(at: standardized) {
                return raced
            }
            throw AtomicFileStoreError.renameFailed(linkErr, standardized.path)
        }
        return token
    }

    private static func readExistingOwnedToken(at url: URL) throws -> UInt64? {
        var st = stat()
        guard lstat(url.path, &st) == 0 else {
            return nil
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw AtomicFileStoreError.nonRegularFileRejected(url.path)
        }
        guard st.st_uid == geteuid() else {
            throw AtomicFileStoreError.openFailed(EACCES, url.path)
        }
        if (st.st_mode & 0o077) != 0 {
            guard chmod(url.path, 0o600) == 0 else {
                throw AtomicFileStoreError.writeFailed(errno, url.path)
            }
        }
        guard let data = try? AtomicFileStore.readData(at: url),
              let raw = String(data: data, encoding: .utf8),
              let parsed = ProxyEnvCodec.parseTelemetryToken(raw),
              parsed != 0
        else {
            return nil
        }
        return parsed
    }

    /// Best-effort loader used by fail-open env writers; returns `nil` without throwing if unavailable.
    public static func loadOrCreateFailOpen(at url: URL) -> UInt64? {
        try? loadOrCreate(at: url)
    }
}

public struct InterposeTelemetrySnapshot: Sendable, Equatable {
    public let generation: UInt64
    public let receiverState: InjectionTelemetryMachine.State
    public let entries: [InjectionTelemetryEvent]
    public let stats: InjectionTelemetryStats
    public let evictedCount: UInt64
    public let pendingWhilePausedCount: UInt64

    public init(
        generation: UInt64 = 0,
        receiverState: InjectionTelemetryMachine.State = .stopped,
        entries: [InjectionTelemetryEvent] = [],
        stats: InjectionTelemetryStats = InjectionTelemetryStats(),
        evictedCount: UInt64 = 0,
        pendingWhilePausedCount: UInt64 = 0
    ) {
        self.generation = generation
        self.receiverState = receiverState
        self.entries = entries
        self.stats = stats
        self.evictedCount = evictedCount
        self.pendingWhilePausedCount = pendingWhilePausedCount
    }
}

/// Hardened, non-blocking AF_UNIX SOCK_DGRAM receiver for `libhimalaya_proxy.dylib` telemetry.
/// - Strictly fail-open: never throws or blocks target launches.
/// - Owns all socket I/O, circular buffering, and decoding on a private serial `DispatchQueue`.
/// - Two-tier throttling: <=2 Hz error badge updates when drawer is closed; ~12.5 Hz snapshot batches when open.
public final class InterposeTelemetryReceiver: @unchecked Sendable {
    private static let logger = Logger(subsystem: "dev.himalaya.infra", category: "InterposeTelemetryReceiver")
    private static let maxSunPathBytes = 103
    private static let receiveBufferBytes: Int32 = 512 * 1024
    private static let maxPacketsPerWake = 256
    private static let openFlushIntervalNs: UInt64 = 80_000_000      // 80ms (~12.5 Hz)
    private static let closedErrorFlushIntervalNs: UInt64 = 500_000_000 // 500ms (<=2 Hz)

    private let socketURL: URL
    private let tokenURL: URL?
    private let fixedToken: UInt64?
    private let queue = DispatchQueue(label: "dev.himalaya.interpose.telemetry", qos: .utility)

    // Guarded exclusively by `queue`
    private var machine = InjectionTelemetryMachine()
    private var buffer: InjectionEventBuffer
    private var expectedToken: UInt64 = 0
    private var readSource: (any DispatchSourceRead)?
    private var boundSocketPath: String?
    private var boundDev: dev_t = 0
    private var boundIno: ino_t = 0
    private var isDrawerOpen = false
    private var pendingWhilePausedCount: UInt64 = 0
    private var frozenPausedEntries: [InjectionTelemetryEvent]? = nil
    private var lastReportedErrorCount: UInt64 = 0
    private var snapshotGeneration: UInt64 = 0
    private var lastSnapshotPushNs: UInt64 = 0
    private var lastErrorPushNs: UInt64 = 0
    private var pendingFlushTimer: (any DispatchSourceTimer)?

    private var onSnapshotHandler: (@Sendable (InterposeTelemetrySnapshot) -> Void)?
    private var onErrorCountHandler: (@Sendable (UInt64) -> Void)?

    public init(
        socketURL: URL,
        tokenURL: URL? = nil,
        fixedToken: UInt64? = nil,
        capacity: Int = 2000
    ) {
        self.socketURL = socketURL.standardizedFileURL
        self.tokenURL = tokenURL?.standardizedFileURL
        self.fixedToken = fixedToken
        self.buffer = InjectionEventBuffer(capacity: capacity)
    }

    deinit {
        // Cancel read source cleanly; cancel handler owns `close(fd)`
        let src = readSource
        let path = boundSocketPath
        let dev = boundDev
        let ino = boundIno
        pendingFlushTimer?.cancel()
        src?.cancel()
        if let path {
            Self.unlinkIfMatching(path: path, dev: dev, ino: ino)
        }
    }

    public func setHandlers(
        onSnapshot: @escaping @Sendable (InterposeTelemetrySnapshot) -> Void,
        onErrorCount: @escaping @Sendable (UInt64) -> Void
    ) {
        queue.async { [weak self] in
            self?.onSnapshotHandler = onSnapshot
            self?.onErrorCountHandler = onErrorCount
        }
    }

    public func start() {
        queue.async { [weak self] in
            self?.applyMachineEvent(.start)
        }
    }

    public func retry() {
        queue.async { [weak self] in
            self?.applyMachineEvent(.retry)
        }
    }

    public func pause() {
        queue.async { [weak self] in
            guard let self else { return }
            let wasListening = self.machine.state.isListening
            self.applyMachineEvent(.pause)
            if wasListening && self.machine.state.isPaused {
                self.frozenPausedEntries = self.buffer.entriesNewestFirst
                self.pendingWhilePausedCount = 0
                self.pushSnapshotNow()
            }
        }
    }

    public func resume() {
        queue.async { [weak self] in
            guard let self else { return }
            self.applyMachineEvent(.resume)
            if self.machine.state.isListening {
                self.frozenPausedEntries = nil
                self.pendingWhilePausedCount = 0
                self.pushSnapshotNow()
            }
        }
    }

    public func stop() {
        queue.async { [weak self] in
            self?.applyMachineEvent(.stop)
        }
    }

    /// Synchronous shutdown used during `applicationWillTerminate` so the socket file is guaranteed unlinked before exit.
    public func stopSync() {
        queue.sync {
            applyMachineEvent(.stop)
        }
    }

    public func clear() {
        queue.async { [weak self] in
            guard let self else { return }
            self.buffer.clear()
            self.frozenPausedEntries = self.machine.state.isPaused ? [] : nil
            self.pendingWhilePausedCount = 0
            self.lastReportedErrorCount = 0
            self.onErrorCountHandler?(0)
            self.pushSnapshotNow()
        }
    }

    public func setDrawerOpen(_ open: Bool) {
        queue.async { [weak self] in
            guard let self else { return }
            self.isDrawerOpen = open
            if open {
                self.rebindIfSocketReplaced()
                self.pushSnapshotNow()
            }
        }
    }

    /// Synchronously suspends the socket listener before Clean Build or Uninstall purges
    /// `telemetry.token` / `hm-t.sock`, returning whether the receiver was paused so
    /// `resumeAfterExternalPurge(wasPaused:)` restores exact prior listening/paused state.
    public func suspendForExternalPurgeSync() -> Bool {
        queue.sync {
            let wasPaused = machine.state.isPaused
            if machine.state.isSocketActive {
                applyMachineEvent(.stop)
            }
            return wasPaused
        }
    }

    /// Rebinds the telemetry listener after Clean Build or Uninstall finishes so a fresh
    /// `telemetry.token` and `hm-t.sock` are immediately live (preserving `.paused` if paused).
    public func resumeAfterExternalPurge(wasPaused: Bool) {
        queue.async { [weak self] in
            guard let self else { return }
            if self.machine.state == .stopped {
                self.applyMachineEvent(.start)
            } else if case .failed = self.machine.state {
                self.applyMachineEvent(.retry)
            } else {
                self.rebindIfSocketReplaced()
            }
            if wasPaused && self.machine.state.isListening {
                self.applyMachineEvent(.pause)
            }
            self.pushSnapshotNow()
        }
    }

    private func rebindIfSocketReplaced() {
        let wasPaused = machine.state.isPaused
        guard (machine.state.isListening || wasPaused),
              let path = boundSocketPath,
              boundIno != 0
        else { return }

        var st = stat()
        let socketIntact = (lstat(path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFSOCK && st.st_dev == boundDev && st.st_ino == boundIno)
        let tokenIntact: Bool = {
            guard fixedToken == nil, let tokenURL else { return true }
            guard let diskToken = try? InterposeTelemetryTokenStore.loadOrCreate(at: tokenURL) else {
                return false
            }
            return diskToken == expectedToken
        }()

        if !socketIntact || !tokenIntact {
            Self.logger.notice("Telemetry socket or token changed externally; rebinding listener (wasPaused=\(wasPaused))")
            applyMachineEvent(.bindFailed(.bindFailed))
            applyMachineEvent(.retry)
            if wasPaused && machine.state.isListening {
                applyMachineEvent(.pause)
            }
        }
    }

    /// Synchronous snapshot accessor primarily for deterministic testing.
    public func currentSnapshotSync() -> InterposeTelemetrySnapshot {
        queue.sync {
            makeSnapshot()
        }
    }

    // MARK: - Machine & Lifecycle (Queue-Isolated)

    private func applyMachineEvent(_ event: InjectionTelemetryMachine.Event) {
        let effects = machine.transition(event: event)
        for effect in effects {
            switch effect {
            case .none:
                break
            case .bindSocket:
                performBindSocket()
            case .unbindSocket:
                performUnbindSocket()
            }
        }
        if isDrawerOpen {
            pushSnapshotNow()
        }
    }

    private func performBindSocket() {
        let path = socketURL.path
        guard path.utf8.count <= Self.maxSunPathBytes else {
            Self.logger.error("Telemetry socket path exceeds Darwin 103-byte sun_path limit: \(path.utf8.count)")
            applyMachineEvent(.bindFailed(.socketPathTooLong))
            return
        }

        let resolvedToken: UInt64
        if let fixedToken {
            resolvedToken = fixedToken
        } else if let tokenURL, let loaded = try? InterposeTelemetryTokenStore.loadOrCreate(at: tokenURL) {
            resolvedToken = loaded
        } else {
            applyMachineEvent(.bindFailed(.tokenUnavailable))
            return
        }
        expectedToken = resolvedToken

        let parentURL = socketURL.deletingLastPathComponent().standardizedFileURL
        do {
            try AtomicFileStore.rejectIfSymlink(at: parentURL)
            try AtomicFileStore.rejectIfSymlink(at: socketURL)
            try FileManager.default.createDirectory(
                at: parentURL,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            Self.logger.error("Telemetry socket directory validation failed: \(error.localizedDescription, privacy: .public)")
            applyMachineEvent(.bindFailed(.insecureDirectory))
            return
        }

        var parentStat = stat()
        guard lstat(parentURL.path, &parentStat) == 0,
              (parentStat.st_mode & S_IFMT) == S_IFDIR,
              parentStat.st_uid == geteuid()
        else {
            applyMachineEvent(.bindFailed(.insecureDirectory))
            return
        }
        if (parentStat.st_mode & 0o077) != 0 {
            guard chmod(parentURL.path, 0o700) == 0 else {
                Self.logger.error("Failed tightening telemetry directory permissions to 0700 (errno=\(errno))")
                applyMachineEvent(.bindFailed(.insecureDirectory))
                return
            }
        }

        // Validate any existing entry at final path before replacing
        var existingStat = stat()
        if lstat(path, &existingStat) == 0 {
            let isSock = (existingStat.st_mode & S_IFMT) == S_IFSOCK
            let ownedByMe = existingStat.st_uid == geteuid()
            guard isSock && ownedByMe else {
                Self.logger.error("Refusing to replace non-socket or foreign file at \(path, privacy: .public)")
                applyMachineEvent(.bindFailed(.insecureDirectory))
                return
            }
        }

        // Bind to a fixed 8-byte temp sibling (<= `hm-t.sock`'s 9 bytes), enforce chmod 0600, then atomically rename
        let tempName = String(format: ".h%06x", UInt32.random(in: 1...0xFF_FFFF))
        let tempURL = parentURL.appendingPathComponent(tempName, isDirectory: false)
        let tempPath = tempURL.path
        guard tempPath.utf8.count <= Self.maxSunPathBytes else {
            applyMachineEvent(.bindFailed(.socketPathTooLong))
            return
        }
        var tempStat = stat()
        if lstat(tempPath, &tempStat) == 0 {
            let isOwnTemp = ((tempStat.st_mode & S_IFMT) == S_IFSOCK) && tempStat.st_uid == geteuid()
            guard isOwnTemp && unlink(tempPath) == 0 else {
                applyMachineEvent(.bindFailed(.insecureDirectory))
                return
            }
        }
        let bindPath = tempPath

        let fd = socket(AF_UNIX, SOCK_DGRAM, 0)
        guard fd >= 0 else {
            applyMachineEvent(.bindFailed(.bindFailed))
            return
        }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)

        var rcvBuf = Self.receiveBufferBytes
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &rcvBuf, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let utf8Bytes = Array(bindPath.utf8)
        let sunPathCapacity = MemoryLayout.size(ofValue: addr.sun_path)
        guard utf8Bytes.count < sunPathCapacity else {
            _ = close(fd)
            applyMachineEvent(.bindFailed(.socketPathTooLong))
            return
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { rawBuf in
            rawBuf.initializeMemory(as: UInt8.self, repeating: 0)
            for (i, b) in utf8Bytes.enumerated() {
                rawBuf[i] = b
            }
        }

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.bind(fd, saPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0 else {
            let err = errno
            Self.logger.error("Telemetry bind failed errno=\(err) path=\(bindPath, privacy: .public)")
            _ = close(fd)
            _ = unlink(tempPath)
            applyMachineEvent(.bindFailed(.bindFailed))
            return
        }

        guard chmod(bindPath, 0o600) == 0 else {
            let err = errno
            Self.logger.error("Telemetry socket chmod(0600) failed errno=\(err)")
            _ = close(fd)
            _ = unlink(tempPath)
            applyMachineEvent(.bindFailed(.insecureDirectory))
            return
        }

        if rename(tempPath, path) != 0 {
            let err = errno
            Self.logger.error("Telemetry socket atomic rename failed errno=\(err)")
            _ = close(fd)
            _ = unlink(tempPath)
            applyMachineEvent(.bindFailed(.bindFailed))
            return
        }

        var boundStat = stat()
        guard lstat(path, &boundStat) == 0,
              (boundStat.st_mode & S_IFMT) == S_IFSOCK,
              boundStat.st_ino != 0
        else {
            _ = close(fd)
            _ = unlink(path)
            applyMachineEvent(.bindFailed(.bindFailed))
            return
        }
        boundDev = boundStat.st_dev
        boundIno = boundStat.st_ino
        boundSocketPath = path

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in
            self?.drainSocket(fd: fd)
        }
        source.setCancelHandler {
            _ = close(fd)
        }
        readSource = source
        source.resume()

        applyMachineEvent(.bindSucceeded)
    }

    private func performUnbindSocket() {
        pendingFlushTimer?.cancel()
        pendingFlushTimer = nil

        if let source = readSource {
            readSource = nil
            source.cancel()
        }
        if let path = boundSocketPath {
            Self.unlinkIfMatching(path: path, dev: boundDev, ino: boundIno)
            boundSocketPath = nil
            boundDev = 0
            boundIno = 0
        }
    }

    private func drainSocket(fd: Int32) {
        var rawPacket = [UInt8](repeating: 0, count: InjectionTelemetryPacketCodec.packetSize)
        var receivedAny = false
        var errorCountChanged = false

        for _ in 0..<Self.maxPacketsPerWake {
            let n = rawPacket.withUnsafeMutableBytes { buf in
                recvfrom(fd, buf.baseAddress, buf.count, 0, nil, nil)
            }
            if n < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    break
                }
                if errno == EINTR {
                    continue
                }
                break
            }
            if n == 0 {
                break
            }
            guard n == InjectionTelemetryPacketCodec.packetSize else { continue }
            let data = Data(rawPacket)
            guard let event = InjectionTelemetryPacketCodec.decode(
                data,
                expectedToken: expectedToken,
                sequenceID: 0
            ) else {
                continue
            }

            let prevErrors = buffer.stats.errorCount
            buffer.append(event)
            receivedAny = true
            if machine.state.isPaused {
                pendingWhilePausedCount &+= 1
            }
            if buffer.stats.errorCount != prevErrors {
                errorCountChanged = true
            }
        }

        guard receivedAny else { return }
        scheduleThrottledNotification(errorCountChanged: errorCountChanged)
    }

    private func scheduleThrottledNotification(errorCountChanged: Bool) {
        let now = DispatchTime.now().uptimeNanoseconds

        if isDrawerOpen {
            if now &- lastSnapshotPushNs >= Self.openFlushIntervalNs {
                pushSnapshotNow()
            } else if pendingFlushTimer == nil {
                let remainingNs = Self.openFlushIntervalNs - (now &- lastSnapshotPushNs)
                scheduleDeferredFlush(delayNs: remainingNs)
            }
        } else if errorCountChanged {
            if now &- lastErrorPushNs >= Self.closedErrorFlushIntervalNs {
                pushErrorCountNow()
            } else if pendingFlushTimer == nil {
                let remainingNs = Self.closedErrorFlushIntervalNs - (now &- lastErrorPushNs)
                scheduleDeferredFlush(delayNs: remainingNs)
            }
        }
    }

    private func scheduleDeferredFlush(delayNs: UInt64) {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .nanoseconds(Int(min(delayNs, 1_000_000_000))))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.pendingFlushTimer?.cancel()
            self.pendingFlushTimer = nil
            if self.isDrawerOpen {
                self.pushSnapshotNow()
            } else {
                self.pushErrorCountNow()
            }
        }
        pendingFlushTimer = timer
        timer.resume()
    }

    private func pushErrorCountNow() {
        let count = buffer.stats.errorCount
        lastErrorPushNs = DispatchTime.now().uptimeNanoseconds
        guard count != lastReportedErrorCount else { return }
        lastReportedErrorCount = count
        onErrorCountHandler?(count)
    }

    private func pushSnapshotNow() {
        pendingFlushTimer?.cancel()
        pendingFlushTimer = nil
        lastSnapshotPushNs = DispatchTime.now().uptimeNanoseconds
        let snapshot = makeSnapshot()
        if snapshot.stats.errorCount != lastReportedErrorCount {
            lastReportedErrorCount = snapshot.stats.errorCount
            lastErrorPushNs = lastSnapshotPushNs
            onErrorCountHandler?(snapshot.stats.errorCount)
        }
        onSnapshotHandler?(snapshot)
    }

    private func makeSnapshot() -> InterposeTelemetrySnapshot {
        snapshotGeneration &+= 1
        let entries = machine.state.isPaused
            ? (frozenPausedEntries ?? buffer.entriesNewestFirst)
            : buffer.entriesNewestFirst
        return InterposeTelemetrySnapshot(
            generation: snapshotGeneration,
            receiverState: machine.state,
            entries: entries,
            stats: buffer.stats,
            evictedCount: buffer.evictedCount,
            pendingWhilePausedCount: machine.state.isPaused ? pendingWhilePausedCount : 0
        )
    }

    private static func unlinkIfMatching(path: String, dev: dev_t, ino: ino_t) {
        guard ino != 0 else { return }
        var st = stat()
        if lstat(path, &st) == 0,
           (st.st_mode & S_IFMT) == S_IFSOCK,
           st.st_dev == dev,
           st.st_ino == ino {
            _ = unlink(path)
        }
    }
}

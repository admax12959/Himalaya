public import Foundation
internal import CoreServices
internal import Darwin
internal import os

/// Coalesced filesystem change notification emitted by ``UsageDirectoryWatcher``.
public struct UsageDirectoryChangeEvent: Sendable, Equatable {
    public let detectedAt: Date
    public let requiresFullRescan: Bool

    public init(detectedAt: Date = Date(), requiresFullRescan: Bool = false) {
        self.detectedAt = detectedAt
        self.requiresFullRescan = requiresFullRescan
    }
}

/// Read-only macOS FSEvents directory watcher for Antigravity usage telemetry roots.
///
/// Monitors existing telemetry root directories without following symlinks, filters out
/// unrelated file noise, and coalesces rapid write bursts using a trailing-edge debounce window.
///
/// Lifecycle & Memory Safety:
/// - `FSEventStreamContext` retains an internal ``StreamCallbackBox`` via `CFAllocatorRetainCallBack`
///   and releases it via `CFAllocatorReleaseCallBack`. The box holds no reference to
///   ``UsageDirectoryWatcher``, preventing retain cycles and guaranteeing the callback context
///   cannot be deallocated while any FSEvents callback is in flight.
/// - ``start(onChange:)`` and ``stop()`` are thread-safe and idempotent.
/// - `onChange` is invoked on a dedicated delivery queue separate from the FSEvents queue with no
///   locks held, so calling ``stop()`` or ``start(onChange:)`` from inside `onChange` cannot deadlock.
public final class UsageDirectoryWatcher: @unchecked Sendable {
    public let roots: [URL]
    public let debounceInterval: TimeInterval

    private let fseventsQueue: DispatchQueue
    private let deliveryQueue: DispatchQueue
    private let sessionLock = OSAllocatedUnfairLock<ActiveSession?>(uncheckedState: nil)

    public init(
        roots: [URL],
        debounceInterval: TimeInterval = 0.25
    ) {
        self.roots = roots
        self.debounceInterval = debounceInterval.isFinite ? max(0, debounceInterval) : 0.25
        let instanceID = UUID().uuidString.prefix(8)
        self.fseventsQueue = DispatchQueue(
            label: "com.himalaya.usage.fsevents.\(instanceID)",
            qos: .utility
        )
        self.deliveryQueue = DispatchQueue(
            label: "com.himalaya.usage.fsevents.delivery.\(instanceID)",
            qos: .utility
        )
    }

    deinit {
        stop()
    }

    /// Starts FSEvents monitoring. Returns `true` if FSEvents stream started successfully for >=1 existing directory.
    /// Idempotent if already started.
    @discardableResult
    public func start(onChange: @escaping @Sendable (UsageDirectoryChangeEvent) -> Void) -> Bool {
        if isRunning {
            return true
        }

        let resolved = Self.resolveExistingWatchDirectories(from: roots)
        guard !resolved.watchedPaths.isEmpty else {
            return isRunning
        }

        let kernelLatency: CFTimeInterval = min(0.05, max(0.0, debounceInterval * 0.5))
        let createFlags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagUseCFTypes
            | kFSEventStreamCreateFlagNoDefer
            | kFSEventStreamCreateFlagFileEvents
            | kFSEventStreamCreateFlagWatchRoot
        )

        enum StartOutcome {
            case started
            case alreadyRunning
            case createFailed
            case startFailed(FSEventStreamRef)
        }

        let outcome: StartOutcome = sessionLock.withLockUnchecked { session in
            if session != nil {
                return .alreadyRunning
            }

            let box = StreamCallbackBox(
                debounceInterval: debounceInterval,
                rootPrefixes: resolved.matchPrefixes,
                fseventsQueue: fseventsQueue,
                deliveryQueue: deliveryQueue,
                onChange: onChange
            )

            var context = FSEventStreamContext(
                version: 0,
                info: Unmanaged.passUnretained(box).toOpaque(),
                retain: Self.retainCallbackBox,
                release: Self.releaseCallbackBox,
                copyDescription: nil
            )

            guard let stream = FSEventStreamCreate(
                kCFAllocatorDefault,
                Self.fsEventsCallback,
                &context,
                resolved.watchedPaths as CFArray,
                FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
                kernelLatency,
                createFlags
            ) else {
                box.cancel()
                return .createFailed
            }

            FSEventStreamSetDispatchQueue(stream, fseventsQueue)

            guard FSEventStreamStart(stream) else {
                box.cancel()
                return .startFailed(stream)
            }

            session = ActiveSession(stream: stream, box: box)
            return .started
        }

        switch outcome {
        case .started, .alreadyRunning:
            return true
        case .createFailed:
            return false
        case .startFailed(let stream):
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            return false
        }
    }

    /// Stops FSEvents monitoring and cancels any pending coalesced event. Idempotent.
    public func stop() {
        let removedSession: ActiveSession? = sessionLock.withLockUnchecked { session in
            guard let current = session else {
                return nil
            }
            session = nil
            return current
        }

        guard let removedSession else {
            return
        }

        removedSession.box.cancel()
        FSEventStreamStop(removedSession.stream)
        FSEventStreamInvalidate(removedSession.stream)
        FSEventStreamRelease(removedSession.stream)
    }

    /// Whether an FSEvents stream is currently active.
    public var isRunning: Bool {
        sessionLock.withLockUnchecked { $0 != nil }
    }

    // MARK: - Internal Path Resolution & Filtering

    internal enum EventDisposition: Equatable, Sendable {
        case ignore
        case change(requiresFullRescan: Bool)
    }

    private struct ResolvedWatchRoots {
        let watchedPaths: [String]
        let matchPrefixes: [String]
    }

    /// Resolves existing real directories without following root symlinks.
    private static func resolveExistingWatchDirectories(from roots: [URL]) -> ResolvedWatchRoots {
        var watchedPaths: [String] = []
        var seenWatchedPaths: Set<String> = []
        var matchPrefixes: [String] = []
        var seenMatchPrefixes: Set<String> = []

        for root in roots {
            guard root.isFileURL else {
                continue
            }
            var normalizedPath = root.standardizedFileURL.path
            while normalizedPath.count > 1 && normalizedPath.hasSuffix("/") {
                normalizedPath.removeLast()
            }
            guard !normalizedPath.isEmpty else {
                continue
            }
            // Reject symlink roots and user-created symlink ancestors (while allowing macOS /var, /tmp, /etc).
            guard (try? AtomicFileStore.rejectIfSymlink(at: root)) != nil else {
                continue
            }

            var statBuf = stat()
            guard Darwin.lstat(normalizedPath, &statBuf) == 0 else {
                continue
            }
            // Refuse symlink roots and non-directory files.
            guard (statBuf.st_mode & S_IFMT) == S_IFDIR else {
                continue
            }

            let canonicalPath: String
            if let resolvedPtr = Darwin.realpath(normalizedPath, nil) {
                var resolved = String(cString: resolvedPtr)
                free(resolvedPtr)
                while resolved.count > 1 && resolved.hasSuffix("/") {
                    resolved.removeLast()
                }
                canonicalPath = resolved.isEmpty ? normalizedPath : resolved
            } else {
                canonicalPath = normalizedPath
            }

            if seenWatchedPaths.insert(canonicalPath).inserted {
                watchedPaths.append(canonicalPath)
            }
            if seenMatchPrefixes.insert(canonicalPath).inserted {
                matchPrefixes.append(canonicalPath)
            }
            if seenMatchPrefixes.insert(normalizedPath).inserted {
                matchPrefixes.append(normalizedPath)
            }
        }

        return ResolvedWatchRoots(
            watchedPaths: watchedPaths,
            matchPrefixes: matchPrefixes
        )
    }

    /// Classifies a raw FSEvents path and flag bitmask into an ignore or coalesced change trigger.
    internal static func classifyEvent(
        path: String,
        flags: FSEventStreamEventFlags,
        rootPrefixes: [String]
    ) -> EventDisposition {
        let rescanMask = FSEventStreamEventFlags(
            kFSEventStreamEventFlagMustScanSubDirs
            | kFSEventStreamEventFlagUserDropped
            | kFSEventStreamEventFlagKernelDropped
            | kFSEventStreamEventFlagRootChanged
        )
        if (flags & rescanMask) != 0 {
            return .change(requiresFullRescan: true)
        }

        let ignoreMask = FSEventStreamEventFlags(
            kFSEventStreamEventFlagHistoryDone
            | kFSEventStreamEventFlagItemIsSymlink
        )
        if (flags & ignoreMask) != 0 {
            return .ignore
        }

        let trimmedPath: Substring
        if path.count > 1 && path.hasSuffix("/") {
            trimmedPath = path.dropLast()
        } else {
            trimmedPath = path[...]
        }

        let lastComponent: Substring
        if let slashIndex = trimmedPath.lastIndex(of: "/") {
            lastComponent = trimmedPath[trimmedPath.index(after: slashIndex)...]
        } else {
            lastComponent = trimmedPath
        }

        let lowerName = lastComponent.lowercased()
        if lowerName.hasSuffix(".db")
            || lowerName.hasSuffix(".db-wal")
            || lowerName.hasSuffix(".db-shm")
            || lowerName == "transcript.jsonl"
            || lowerName == "transcript_full.jsonl"
        {
            return .change(requiresFullRescan: false)
        }

        let isDirectory = (flags & FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsDir)) != 0
        let isDirectoryMutation = (flags & FSEventStreamEventFlags(
            kFSEventStreamEventFlagItemCreated
            | kFSEventStreamEventFlagItemRenamed
            | kFSEventStreamEventFlagItemRemoved
        )) != 0
        if isDirectory && isDirectoryMutation {
            let candidate = relativePath(of: trimmedPath, underAnyOf: rootPrefixes) ?? trimmedPath
            if !candidate.isEmpty {
                let components = candidate.split(separator: "/")
                if components.contains(where: { $0 == "conversations" || $0 == "brain" }) {
                    return .change(requiresFullRescan: false)
                }
            }
        }

        return .ignore
    }

    private static func relativePath(of path: Substring, underAnyOf prefixes: [String]) -> Substring? {
        for prefix in prefixes {
            if prefix == "/" {
                if path.hasPrefix("/") {
                    return path.dropFirst()
                }
                continue
            }
            guard path.utf8.count >= prefix.utf8.count,
                  path.utf8.starts(with: prefix.utf8) else {
                continue
            }
            let splitIndex = path.utf8.index(path.utf8.startIndex, offsetBy: prefix.utf8.count)
            if splitIndex == path.utf8.endIndex {
                return ""
            }
            if path.utf8[splitIndex] == UInt8(ascii: "/") {
                let nextIndex = path.utf8.index(after: splitIndex)
                return path[nextIndex...]
            }
        }
        return nil
    }

    // MARK: - FSEvents C Callbacks

    private static let retainCallbackBox: CFAllocatorRetainCallBack = { info in
        guard let info else { return nil }
        _ = Unmanaged<StreamCallbackBox>.fromOpaque(info).retain()
        return info
    }

    private static let releaseCallbackBox: CFAllocatorReleaseCallBack = { info in
        guard let info else { return }
        Unmanaged<StreamCallbackBox>.fromOpaque(info).release()
    }

    private static let fsEventsCallback: FSEventStreamCallback = {
        _,
        clientCallBackInfo,
        numEvents,
        eventPaths,
        eventFlags,
        _ in
        guard let clientCallBackInfo, numEvents > 0 else {
            return
        }
        let box = Unmanaged<StreamCallbackBox>.fromOpaque(clientCallBackInfo).takeUnretainedValue()
        let cfPaths = Unmanaged<CFArray>.fromOpaque(eventPaths).takeUnretainedValue()
        box.handleRawEvents(
            cfPaths: cfPaths,
            numEvents: numEvents,
            eventFlags: eventFlags
        )
    }

    // MARK: - Internal Session & Coalescing Box

    private struct ActiveSession {
        let stream: FSEventStreamRef
        let box: StreamCallbackBox
    }

    private final class StreamCallbackBox: @unchecked Sendable {
        private struct State {
            var isCancelled: Bool = false
            var pendingRequiresFullRescan: Bool = false
            var generation: UInt64 = 0
            var pendingWorkItem: DispatchWorkItem?
            var onChange: (@Sendable (UsageDirectoryChangeEvent) -> Void)?
        }

        private let debounceInterval: TimeInterval
        private let rootPrefixes: [String]
        private let fseventsQueue: DispatchQueue
        private let deliveryQueue: DispatchQueue
        private let lock: OSAllocatedUnfairLock<State>

        init(
            debounceInterval: TimeInterval,
            rootPrefixes: [String],
            fseventsQueue: DispatchQueue,
            deliveryQueue: DispatchQueue,
            onChange: @escaping @Sendable (UsageDirectoryChangeEvent) -> Void
        ) {
            self.debounceInterval = debounceInterval
            self.rootPrefixes = rootPrefixes
            self.fseventsQueue = fseventsQueue
            self.deliveryQueue = deliveryQueue
            self.lock = OSAllocatedUnfairLock(
                uncheckedState: State(onChange: onChange)
            )
        }

        func cancel() {
            let workItemToCancel: DispatchWorkItem? = lock.withLockUnchecked { state in
                state.isCancelled = true
                state.onChange = nil
                state.pendingRequiresFullRescan = false
                state.generation &+= 1
                let existing = state.pendingWorkItem
                state.pendingWorkItem = nil
                return existing
            }
            workItemToCancel?.cancel()
        }

        func handleRawEvents(
            cfPaths: CFArray,
            numEvents: Int,
            eventFlags: UnsafePointer<FSEventStreamEventFlags>
        ) {
            let count = min(numEvents, Int(CFArrayGetCount(cfPaths)))
            guard count > 0 else {
                return
            }

            var matchedRelevantEvent = false
            var requiresFullRescan = false

            for index in 0..<count {
                guard let rawPath = CFArrayGetValueAtIndex(cfPaths, index) else {
                    continue
                }
                let path = Unmanaged<CFString>.fromOpaque(rawPath).takeUnretainedValue() as String
                let flags = eventFlags[index]
                switch UsageDirectoryWatcher.classifyEvent(
                    path: path,
                    flags: flags,
                    rootPrefixes: rootPrefixes
                ) {
                case .ignore:
                    continue
                case .change(let fullRescan):
                    matchedRelevantEvent = true
                    if fullRescan {
                        requiresFullRescan = true
                    }
                }
                if requiresFullRescan {
                    break
                }
            }

            guard matchedRelevantEvent else {
                return
            }
            scheduleCoalescedEmission(requiresFullRescan: requiresFullRescan)
        }

        private func scheduleCoalescedEmission(requiresFullRescan: Bool) {
            let scheduled: (previous: DispatchWorkItem?, next: DispatchWorkItem)? = lock.withLockUnchecked { state in
                guard !state.isCancelled, state.onChange != nil else {
                    return nil
                }
                if requiresFullRescan {
                    state.pendingRequiresFullRescan = true
                }
                let previous = state.pendingWorkItem
                state.generation &+= 1
                let scheduledGeneration = state.generation
                let next = DispatchWorkItem { [weak self] in
                    self?.flushPendingEvent(expectedGeneration: scheduledGeneration)
                }
                state.pendingWorkItem = next
                return (previous, next)
            }

            guard let scheduled else {
                return
            }
            scheduled.previous?.cancel()

            if debounceInterval <= 0 {
                fseventsQueue.async(execute: scheduled.next)
            } else {
                fseventsQueue.asyncAfter(
                    deadline: .now() + debounceInterval,
                    execute: scheduled.next
                )
            }
        }

        private func flushPendingEvent(expectedGeneration: UInt64) {
            let pendingRescan: Bool? = lock.withLockUnchecked { state in
                guard !state.isCancelled,
                      state.generation == expectedGeneration,
                      state.onChange != nil else {
                    return nil
                }
                let requiresFullRescan = state.pendingRequiresFullRescan
                state.pendingRequiresFullRescan = false
                state.pendingWorkItem = nil
                return requiresFullRescan
            }

            guard let requiresFullRescan = pendingRescan else {
                return
            }
            let event = UsageDirectoryChangeEvent(
                detectedAt: Date(),
                requiresFullRescan: requiresFullRescan
            )

            deliveryQueue.async { [weak self] in
                guard let self else {
                    return
                }
                let handler: (@Sendable (UsageDirectoryChangeEvent) -> Void)? = self.lock.withLockUnchecked { state in
                    guard !state.isCancelled else {
                        return nil
                    }
                    return state.onChange
                }
                handler?(event)
            }
        }
    }
}

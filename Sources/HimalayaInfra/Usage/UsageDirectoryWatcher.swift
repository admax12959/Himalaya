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
public final class UsageDirectoryWatcher: @unchecked Sendable {
    public let roots: [URL]
    public let debounceInterval: TimeInterval

    private let fseventsQueue: DispatchQueue
    private let deliveryQueue: DispatchQueue
    private let sessionLock = OSAllocatedUnfairLock<ActiveSession?>(uncheckedState: nil)

    public init(roots: [URL], debounceInterval: TimeInterval = 0.25) {
        self.roots = roots
        self.debounceInterval = debounceInterval.isFinite ? max(0, debounceInterval) : 0.25
        let instanceID = UUID().uuidString.prefix(8)
        self.fseventsQueue = DispatchQueue(label: "com.himalaya.usage.fsevents.\(instanceID)", qos: .utility)
        self.deliveryQueue = DispatchQueue(label: "com.himalaya.usage.fsevents.delivery.\(instanceID)", qos: .utility)
    }

    deinit { stop() }

    /// Starts FSEvents monitoring. Returns `true` if FSEvents stream started successfully for >=1 existing directory.
    @discardableResult
    public func start(onChange: @escaping @Sendable (UsageDirectoryChangeEvent) -> Void) -> Bool {
        if isRunning { return true }
        let resolved = Self.resolveExistingWatchDirectories(from: roots)
        guard !resolved.watchedPaths.isEmpty else { return isRunning }

        let kernelLatency: CFTimeInterval = min(0.05, max(0.0, debounceInterval * 0.5))
        let createFlags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagNoDefer
            | kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot
        )

        enum StartOutcome { case started, alreadyRunning, createFailed, startFailed(FSEventStreamRef) }

        let outcome: StartOutcome = sessionLock.withLockUnchecked { session in
            if session != nil { return .alreadyRunning }
            let box = StreamCallbackBox(
                debounceInterval: debounceInterval, rootPrefixes: resolved.matchPrefixes,
                fseventsQueue: fseventsQueue, deliveryQueue: deliveryQueue, onChange: onChange
            )
            var context = FSEventStreamContext(
                version: 0, info: Unmanaged.passUnretained(box).toOpaque(),
                retain: Self.retainCallbackBox, release: Self.releaseCallbackBox, copyDescription: nil
            )
            guard let stream = FSEventStreamCreate(
                kCFAllocatorDefault, Self.fsEventsCallback, &context,
                resolved.watchedPaths as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
                kernelLatency, createFlags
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
        case .started, .alreadyRunning: return true
        case .createFailed: return false
        case .startFailed(let stream):
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            return false
        }
    }

    /// Stops FSEvents monitoring and cancels any pending coalesced event. Idempotent.
    public func stop() {
        let removed: ActiveSession? = sessionLock.withLockUnchecked { session in
            defer { session = nil }
            return session
        }
        guard let removed else { return }
        removed.box.cancel()
        FSEventStreamStop(removed.stream)
        FSEventStreamInvalidate(removed.stream)
        FSEventStreamRelease(removed.stream)
    }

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

    private static func trimTrailingSlashes(_ path: String) -> String {
        var out = path
        while out.count > 1 && out.hasSuffix("/") { out.removeLast() }
        return out
    }

    /// Resolves existing real directories without following root symlinks.
    private static func resolveExistingWatchDirectories(from roots: [URL]) -> ResolvedWatchRoots {
        var watchedPaths: [String] = [], seenWatched: Set<String> = []
        var matchPrefixes: [String] = [], seenPrefixes: Set<String> = []

        for root in roots where root.isFileURL {
            let normalized = trimTrailingSlashes(root.standardizedFileURL.path)
            guard !normalized.isEmpty,
                  (try? AtomicFileStore.rejectIfSymlink(at: root)) != nil else { continue }

            var st = stat()
            guard Darwin.lstat(normalized, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { continue }

            let canonical: String
            if let ptr = Darwin.realpath(normalized, nil) {
                let resolved = trimTrailingSlashes(String(cString: ptr))
                free(ptr)
                canonical = resolved.isEmpty ? normalized : resolved
            } else {
                canonical = normalized
            }

            if seenWatched.insert(canonical).inserted { watchedPaths.append(canonical) }
            if seenPrefixes.insert(canonical).inserted { matchPrefixes.append(canonical) }
            if seenPrefixes.insert(normalized).inserted { matchPrefixes.append(normalized) }
        }
        return ResolvedWatchRoots(watchedPaths: watchedPaths, matchPrefixes: matchPrefixes)
    }

    /// Classifies a raw FSEvents path and flag bitmask into an ignore or coalesced change trigger.
    internal static func classifyEvent(
        path: String,
        flags: FSEventStreamEventFlags,
        rootPrefixes: [String]
    ) -> EventDisposition {
        let rescanMask = FSEventStreamEventFlags(
            kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped
            | kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagRootChanged
        )
        if (flags & rescanMask) != 0 { return .change(requiresFullRescan: true) }

        let ignoreMask = FSEventStreamEventFlags(kFSEventStreamEventFlagHistoryDone | kFSEventStreamEventFlagItemIsSymlink)
        if (flags & ignoreMask) != 0 { return .ignore }

        let trimmedPath = (path.count > 1 && path.hasSuffix("/")) ? path.dropLast() : path[...]
        let lastComponent = trimmedPath.lastIndex(of: "/").map { trimmedPath[trimmedPath.index(after: $0)...] } ?? trimmedPath
        let lowerName = lastComponent.lowercased()

        if lowerName.hasSuffix(".db") || lowerName.hasSuffix(".db-wal") || lowerName.hasSuffix(".db-shm")
            || lowerName == "transcript.jsonl" || lowerName == "transcript_full.jsonl" {
            return .change(requiresFullRescan: false)
        }

        let isDirectory = (flags & FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsDir)) != 0
        let isDirMutation = (flags & FSEventStreamEventFlags(
            kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemRenamed | kFSEventStreamEventFlagItemRemoved
        )) != 0
        if isDirectory && isDirMutation {
            let candidate = relativePath(of: trimmedPath, underAnyOf: rootPrefixes) ?? trimmedPath
            if !candidate.isEmpty, candidate.split(separator: "/").contains(where: { $0 == "conversations" || $0 == "brain" }) {
                return .change(requiresFullRescan: false)
            }
        }
        return .ignore
    }

    private static func relativePath(of path: Substring, underAnyOf prefixes: [String]) -> Substring? {
        for prefix in prefixes {
            if prefix == "/" { return path.hasPrefix("/") ? path.dropFirst() : nil }
            guard path.utf8.count >= prefix.utf8.count, path.utf8.starts(with: prefix.utf8) else { continue }
            let splitIndex = path.utf8.index(path.utf8.startIndex, offsetBy: prefix.utf8.count)
            if splitIndex == path.utf8.endIndex { return "" }
            if path.utf8[splitIndex] == UInt8(ascii: "/") { return path[path.utf8.index(after: splitIndex)...] }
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

    private static let fsEventsCallback: FSEventStreamCallback = { _, info, numEvents, eventPaths, eventFlags, _ in
        guard let info, numEvents > 0 else { return }
        let box = Unmanaged<StreamCallbackBox>.fromOpaque(info).takeUnretainedValue()
        let cfPaths = Unmanaged<CFArray>.fromOpaque(eventPaths).takeUnretainedValue()
        box.handleRawEvents(cfPaths: cfPaths, numEvents: numEvents, eventFlags: eventFlags)
    }

    // MARK: - Internal Session & Coalescing Box

    private struct ActiveSession {
        let stream: FSEventStreamRef
        let box: StreamCallbackBox
    }

    private final class StreamCallbackBox: @unchecked Sendable {
        private struct State {
            var isCancelled = false
            var pendingRequiresFullRescan = false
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
            debounceInterval: TimeInterval, rootPrefixes: [String],
            fseventsQueue: DispatchQueue, deliveryQueue: DispatchQueue,
            onChange: @escaping @Sendable (UsageDirectoryChangeEvent) -> Void
        ) {
            self.debounceInterval = debounceInterval
            self.rootPrefixes = rootPrefixes
            self.fseventsQueue = fseventsQueue
            self.deliveryQueue = deliveryQueue
            self.lock = OSAllocatedUnfairLock(uncheckedState: State(onChange: onChange))
        }

        func cancel() {
            let item: DispatchWorkItem? = lock.withLockUnchecked { state in
                state.isCancelled = true
                state.onChange = nil
                state.pendingRequiresFullRescan = false
                state.generation &+= 1
                defer { state.pendingWorkItem = nil }
                return state.pendingWorkItem
            }
            item?.cancel()
        }

        func handleRawEvents(cfPaths: CFArray, numEvents: Int, eventFlags: UnsafePointer<FSEventStreamEventFlags>) {
            let count = min(numEvents, Int(CFArrayGetCount(cfPaths)))
            guard count > 0 else { return }

            var matched = false
            var requiresFullRescan = false
            for index in 0..<count {
                guard let rawPath = CFArrayGetValueAtIndex(cfPaths, index) else { continue }
                let path = Unmanaged<CFString>.fromOpaque(rawPath).takeUnretainedValue() as String
                if case .change(let fullRescan) = UsageDirectoryWatcher.classifyEvent(
                    path: path, flags: eventFlags[index], rootPrefixes: rootPrefixes
                ) {
                    matched = true
                    if fullRescan { requiresFullRescan = true; break }
                }
            }
            if matched { scheduleCoalescedEmission(requiresFullRescan: requiresFullRescan) }
        }

        private func scheduleCoalescedEmission(requiresFullRescan: Bool) {
            let scheduled: (previous: DispatchWorkItem?, next: DispatchWorkItem)? = lock.withLockUnchecked { state in
                guard !state.isCancelled, state.onChange != nil else { return nil }
                if requiresFullRescan { state.pendingRequiresFullRescan = true }
                let previous = state.pendingWorkItem
                state.generation &+= 1
                let gen = state.generation
                let next = DispatchWorkItem { [weak self] in self?.flushPendingEvent(expectedGeneration: gen) }
                state.pendingWorkItem = next
                return (previous, next)
            }
            guard let scheduled else { return }
            scheduled.previous?.cancel()
            if debounceInterval <= 0 {
                fseventsQueue.async(execute: scheduled.next)
            } else {
                fseventsQueue.asyncAfter(deadline: .now() + debounceInterval, execute: scheduled.next)
            }
        }

        private func flushPendingEvent(expectedGeneration: UInt64) {
            let pendingRescan: Bool? = lock.withLockUnchecked { state in
                guard !state.isCancelled, state.generation == expectedGeneration, state.onChange != nil else { return nil }
                let rescan = state.pendingRequiresFullRescan
                state.pendingRequiresFullRescan = false
                state.pendingWorkItem = nil
                return rescan
            }
            guard let requiresFullRescan = pendingRescan else { return }
            let event = UsageDirectoryChangeEvent(detectedAt: Date(), requiresFullRescan: requiresFullRescan)
            deliveryQueue.async { [weak self] in
                guard let self else { return }
                let handler = self.lock.withLockUnchecked { $0.isCancelled ? nil : $0.onChange }
                handler?(event)
            }
        }
    }
}

import AppKit
import Foundation
import HimalayaCore
import HimalayaDesign
import HimalayaInfra
import os
import SwiftUI

/// Explicit action confirmation state machine for Logs toolbar actions (zero loose booleans).
public enum LogsActionFeedback: Equatable, Sendable {
    case idle
    case copied
    case cleared
}

/// Explicit per-row single-entry copy confirmation state.
public enum LogEntryCopyFeedback: Equatable, Sendable {
    case idle
    case copied(UInt64)
}

/// Explicit two-step in-place clear confirmation FSM (3.0s countdown, zero modal).
public enum LogsClearMachine: Equatable, Sendable {
    case idle
    case confirmingClear(remainingSeconds: Int)

    public var isConfirming: Bool {
        if case .confirmingClear = self {
            return true
        }
        return false
    }

    public var remainingSeconds: Int? {
        if case .confirmingClear(let seconds) = self {
            return seconds
        }
        return nil
    }
}

/// Explicit stream auto-follow state machine (paused whenever scroll `origin.y > 2pt`).
public enum LogStreamFollowState: Equatable, Sendable {
    case following
    case paused(pendingNewCount: Int)

    public var isFollowing: Bool {
        self == .following
    }

    public var pendingNewCount: Int {
        if case .paused(let count) = self {
            return count
        }
        return 0
    }
}

@MainActor
@Observable
public final class LogsViewModel {
    public private(set) var snapshot: AppLogSnapshot
    public private(set) var actionFeedback: LogsActionFeedback = .idle
    public private(set) var entryCopyFeedback: LogEntryCopyFeedback = .idle
    public private(set) var clearMachine: LogsClearMachine = .idle
    public private(set) var followState: LogStreamFollowState = .following
    /// Cached filtered entries ordered newest-first (zero allocation during scrolling).
    public private(set) var cachedFilteredEntries: [AppLogEntry] = []
    /// Monotonic revision incremented whenever `cachedFilteredEntries` changes for O(1) table diffing.
    public private(set) var filterRevision: UInt64 = 0
    /// Monotonic token incremented ONLY when user filter criteria (level/category/search) change,
    /// commanding the native table view to reset to `y = 0` and resume following.
    public private(set) var filterResetToken: UInt64 = 0
    /// Monotonic token incremented when the user clicks the "Back to top" pill.
    public private(set) var scrollToTopToken: UInt64 = 0
    /// Lifted selected entry ID preserved across tab switches.
    public var selectedEntryID: UInt64? = nil
    /// Most recently copied log text and entry count (deterministic test & toast telemetry).
    public private(set) var lastCopiedPlainText: String? = nil
    public private(set) var lastCopiedEntryCount: Int = 0

    public static let searchDebounceMs: Int = 120

    /// Display-side minimum level filter (`nil` displays all captured levels).
    public var filterLevel: AppLogLevel? = nil {
        didSet {
            if oldValue != filterLevel {
                flushPendingSearchDebounce()
                handleFilterCriteriaChanged()
            }
        }
    }
    /// Display-side module category filter (`nil` displays all categories).
    public var selectedCategory: AppLogCategory? = nil {
        didSet {
            if oldValue != selectedCategory {
                flushPendingSearchDebounce()
                handleFilterCriteriaChanged()
            }
        }
    }
    /// Case-insensitive substring search across message, source, category, and level (120ms debounced; immediate on clear).
    public var searchQuery: String = "" {
        didSet {
            if oldValue != searchQuery {
                scheduleSearchQueryUpdate()
            }
        }
    }

    private enum ManagedTaskSlot: Hashable, Sendable {
        case searchDebounce
        case throttleRefresh
        case actionFeedback
        case entryCopyFeedback
        case clearCountdown
    }

    @ObservationIgnored private let preferencesController: AppPreferencesController
    @ObservationIgnored private let logCenter: AppLogCenter
    @ObservationIgnored private let enableIO: Bool
    @ObservationIgnored private let observerTokenLock = OSAllocatedUnfairLock<UUID?>(initialState: nil)
    @ObservationIgnored private let managedTasksLock = OSAllocatedUnfairLock<[ManagedTaskSlot: Task<Void, Never>]>(initialState: [:])
    @ObservationIgnored private var visibilityState: VisibilityState = .hidden
    @ObservationIgnored private var pendingRefreshState: PendingRefreshState = .none
    @ObservationIgnored private var throttleRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var searchDebounceTask: Task<Void, Never>?
    @ObservationIgnored private var searchDebounceGeneration: UInt64 = 0
    @ObservationIgnored private var appliedSearchQuery: String = ""
    @ObservationIgnored private var formattedTimestampCache: [UInt64: String] = [:]
    @ObservationIgnored private var actionFeedbackTask: Task<Void, Never>?
    @ObservationIgnored private var entryCopyFeedbackTask: Task<Void, Never>?
    @ObservationIgnored private var clearCountdownTask: Task<Void, Never>?

    private enum VisibilityState: Equatable {
        case hidden
        case visible
    }

    private enum PendingRefreshState: Equatable {
        case none
        case pending
    }

    public init(
        preferencesController: AppPreferencesController,
        logCenter: AppLogCenter = .shared,
        enableIO: Bool = true,
        overrideSnapshot: AppLogSnapshot? = nil
    ) {
        self.preferencesController = preferencesController
        self.logCenter = logCenter
        self.enableIO = enableIO

        if let overrideSnapshot {
            self.snapshot = overrideSnapshot
        } else if enableIO {
            self.snapshot = logCenter.snapshot()
        } else {
            self.snapshot = Self.makeSampleSnapshot(
                minimumLevel: preferencesController.logLevel,
                logFileURL: logCenter.paths.appLogURL,
                evictedCount: 0
            )
        }
        self.rebuildTimestampCache(for: self.snapshot.entries)
        self.recomputeFilteredEntries()

        if enableIO {
            startObserving()
        }
    }

    deinit {
        stopObserving()
        let tasks = managedTasksLock.withLock { table -> [Task<Void, Never>] in
            let active = Array(table.values)
            table.removeAll()
            return active
        }
        for task in tasks {
            task.cancel()
        }
    }

    private func setManagedTask(_ task: Task<Void, Never>?, for slot: ManagedTaskSlot) {
        let previous = managedTasksLock.withLock { table -> Task<Void, Never>? in
            let old = table[slot]
            if let task {
                table[slot] = task
            } else {
                table.removeValue(forKey: slot)
            }
            return old
        }
        if let previous, previous != task {
            previous.cancel()
        }
    }

    // MARK: - Global Output Level Sync (Owned by Settings / AppPreferencesController)

    public func handleExternalLogLevelChanged(_ level: AppLogLevel) {
        if enableIO {
            if visibilityState == .visible {
                refreshSnapshot()
            } else {
                pendingRefreshState = .pending
            }
        } else if snapshot.minimumLevel != level {
            snapshot = AppLogSnapshot(
                entries: snapshot.entries,
                capacity: snapshot.capacity,
                totalWritten: snapshot.totalWritten,
                evictedCount: snapshot.evictedCount,
                minimumLevel: level,
                revision: snapshot.revision &+ 1,
                logFileURL: snapshot.logFileURL
            )
        }
    }

    // MARK: - Ring Buffer Stats & Derived Projections

    public var entryCount: Int {
        snapshot.entries.count
    }

    public var capacity: Int {
        snapshot.capacity
    }

    public var evictedCount: UInt64 {
        snapshot.evictedCount
    }

    public var totalWritten: UInt64 {
        snapshot.totalWritten
    }

    public var logFileURL: URL {
        snapshot.logFileURL
    }

    public var isCopyConfirmed: Bool {
        actionFeedback == .copied
    }

    public var isClearConfirmed: Bool {
        actionFeedback == .cleared
    }

    public var copiedEntryID: UInt64? {
        if case .copied(let id) = entryCopyFeedback {
            return id
        }
        return nil
    }

    public var selectedEntry: AppLogEntry? {
        guard let selectedEntryID else { return nil }
        return cachedFilteredEntries.first(where: { $0.id == selectedEntryID })
    }

    public var hasActiveFilters: Bool {
        filterLevel != nil
            || selectedCategory != nil
            || !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var isScrollToTopPillVisible: Bool {
        followState.pendingNewCount > 0
    }

    /// Filtered entries ordered newest-first for live operational debugging (backed by cache).
    public var filteredEntries: [AppLogEntry] {
        cachedFilteredEntries
    }

    // MARK: - Two-Step In-Place Clear Confirmation Machine

    public func handleClearButtonTap(l10n: L10n? = nil) {
        guard entryCount > 0 else {
            cancelClearConfirmation()
            return
        }
        switch clearMachine {
        case .idle:
            startClearConfirmationCountdown()
        case .confirmingClear:
            cancelClearConfirmation()
            clearLogs(l10n: l10n)
        }
    }

    public func cancelClearConfirmation() {
        clearCountdownTask?.cancel()
        clearCountdownTask = nil
        setManagedTask(nil, for: .clearCountdown)
        if clearMachine != .idle {
            clearMachine = .idle
        }
    }

    private func startClearConfirmationCountdown() {
        clearCountdownTask?.cancel()
        clearMachine = .confirmingClear(remainingSeconds: 3)
        let task = Task { @MainActor [weak self] in
            for remaining in [2, 1] {
                do {
                    try await Task.sleep(for: .seconds(1))
                } catch {
                    return
                }
                guard !Task.isCancelled, let self else { return }
                guard self.clearMachine.isConfirming else { return }
                self.clearMachine = .confirmingClear(remainingSeconds: remaining)
            }
            do {
                try await Task.sleep(for: .seconds(1))
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            self.clearMachine = .idle
            self.clearCountdownTask = nil
            self.setManagedTask(nil, for: .clearCountdown)
        }
        clearCountdownTask = task
        setManagedTask(task, for: .clearCountdown)
    }

    // MARK: - Follow & Scroll Controls

    public func updateScrollFollow(isAtTop: Bool) {
        if isAtTop {
            if followState != .following {
                followState = .following
            }
        } else if followState.isFollowing {
            followState = .paused(pendingNewCount: 0)
        }
    }

    public func recordNewEntriesWhilePaused(_ insertedCount: Int) {
        guard insertedCount > 0 else { return }
        switch followState {
        case .following:
            followState = .paused(pendingNewCount: insertedCount)
        case .paused(let existing):
            followState = .paused(pendingNewCount: existing + insertedCount)
        }
    }

    public func requestScrollToTop() {
        followState = .following
        scrollToTopToken &+= 1
    }

    public func resetFilters() {
        let hadFilters = hasActiveFilters
        filterLevel = nil
        selectedCategory = nil
        searchQuery = ""
        if !hadFilters {
            requestScrollToTop()
        }
    }

    public func clearSelection() {
        selectedEntryID = nil
    }

    // MARK: - Actions & Visibility-Gated Throttled Refresh

    public func setVisible(_ visible: Bool) {
        let next: VisibilityState = visible ? .visible : .hidden
        guard visibilityState != next else { return }
        visibilityState = next
        if visible {
            if pendingRefreshState == .pending {
                pendingRefreshState = .none
                throttleRefreshTask?.cancel()
                throttleRefreshTask = nil
                setManagedTask(nil, for: .throttleRefresh)
                refreshSnapshot()
            }
        } else {
            throttleRefreshTask?.cancel()
            throttleRefreshTask = nil
            setManagedTask(nil, for: .throttleRefresh)
            cancelClearConfirmation()
        }
    }

    public func formattedTimestamp(for entry: AppLogEntry) -> String {
        if let cached = formattedTimestampCache[entry.id] {
            return cached
        }
        let formatted = Self.formatTimestamp(entry.timestamp, calendar: Calendar.current)
        formattedTimestampCache[entry.id] = formatted
        return formatted
    }

    public func refreshSnapshot() {
        guard enableIO else { return }
        let latest = logCenter.snapshot()
        guard latest.revision != snapshot.revision || latest.entries.count != snapshot.entries.count else {
            return
        }
        rebuildTimestampCache(for: latest.entries)
        snapshot = latest
        recomputeFilteredEntries()
        if entryCount == 0 {
            cancelClearConfirmation()
        }
    }

    public func clearLogs(l10n: L10n? = nil) {
        cancelClearConfirmation()
        selectedEntryID = nil
        followState = .following
        if enableIO {
            logCenter.clear()
            pendingRefreshState = .none
            refreshSnapshot()
        } else {
            snapshot = AppLogSnapshot(
                entries: [],
                capacity: snapshot.capacity,
                totalWritten: 0,
                evictedCount: 0,
                minimumLevel: snapshot.minimumLevel,
                revision: snapshot.revision &+ 1,
                logFileURL: snapshot.logFileURL
            )
            formattedTimestampCache.removeAll(keepingCapacity: true)
            recomputeFilteredEntries()
        }
        flashActionFeedback(.cleared)
        if enableIO {
            let text = (l10n ?? preferencesController.l10n).logsClearedToast
            HimalayaToastCenter.shared.show(text, tone: .info, deduplicationKey: "logs.clear")
        }
    }

    /// Appends a deterministic sample log entry in zero-IO mode for `--gui-smoke` scroll-pinning verification.
    public func appendSampleEntryForSmoke() {
        let nextID = (snapshot.entries.map(\.id).max() ?? 1000) + 1
        let nextTimestamp = (snapshot.entries.last?.timestamp ?? Date()).addingTimeInterval(0.35)
        let entry = AppLogEntry(
            id: nextID,
            timestamp: nextTimestamp,
            level: .info,
            category: .diagnostics,
            source: "NetworkDiagnosticsService",
            message: "Smoke appended live probe event #\(nextID) (socks5=ok, tls=204, latency=14ms)"
        )
        var updatedEntries = snapshot.entries
        updatedEntries.append(entry)
        if updatedEntries.count > snapshot.capacity {
            updatedEntries.removeFirst(updatedEntries.count - snapshot.capacity)
        }
        formattedTimestampCache[entry.id] = Self.formatTimestamp(entry.timestamp, calendar: Calendar.current)
        snapshot = AppLogSnapshot(
            entries: updatedEntries,
            capacity: snapshot.capacity,
            totalWritten: snapshot.totalWritten &+ 1,
            evictedCount: snapshot.evictedCount,
            minimumLevel: snapshot.minimumLevel,
            revision: snapshot.revision &+ 1,
            logFileURL: snapshot.logFileURL
        )
        recomputeFilteredEntries()
    }

    private func scheduleSearchQueryUpdate() {
        searchDebounceTask?.cancel()
        searchDebounceTask = nil
        setManagedTask(nil, for: .searchDebounce)
        searchDebounceGeneration &+= 1
        let expectedGeneration = searchDebounceGeneration

        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            if !appliedSearchQuery.isEmpty {
                appliedSearchQuery = ""
                handleFilterCriteriaChanged()
            }
            return
        }

        let targetQuery = searchQuery
        let task = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(Self.searchDebounceMs))
            } catch {
                return
            }
            guard !Task.isCancelled, let self, self.searchDebounceGeneration == expectedGeneration else {
                return
            }
            self.searchDebounceTask = nil
            self.setManagedTask(nil, for: .searchDebounce)
            if self.appliedSearchQuery != targetQuery {
                self.appliedSearchQuery = targetQuery
                self.handleFilterCriteriaChanged()
            }
        }
        searchDebounceTask = task
        setManagedTask(task, for: .searchDebounce)
    }

    internal func applySearchQueryImmediately(_ query: String) {
        searchQuery = query
        flushPendingSearchDebounce()
        handleFilterCriteriaChanged()
    }

    private func flushPendingSearchDebounce() {
        searchDebounceTask?.cancel()
        searchDebounceTask = nil
        setManagedTask(nil, for: .searchDebounce)
        searchDebounceGeneration &+= 1
        appliedSearchQuery = searchQuery
    }

    private func handleFilterCriteriaChanged() {
        followState = .following
        filterResetToken &+= 1
        recomputeFilteredEntries()
    }

    private func recomputeFilteredEntries() {
        let trimmedQuery = appliedSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let minDisplayLevel = filterLevel
        let categoryFilter = selectedCategory

        let nextEntries: [AppLogEntry]
        if minDisplayLevel == nil && categoryFilter == nil && trimmedQuery.isEmpty {
            nextEntries = Array(snapshot.entries.reversed())
        } else {
            let hasQuery = !trimmedQuery.isEmpty
            let loweredASCIINeedle: [UInt8]?
            let matchingCategories: Set<AppLogCategory>
            let matchingLevels: Set<AppLogLevel>

            if hasQuery {
                let queryBytes = Array(trimmedQuery.utf8)
                let isASCII = queryBytes.allSatisfy { $0 < 0x80 }
                if isASCII {
                    let lowered = queryBytes.map { Self.asciiLower($0) }
                    loweredASCIINeedle = lowered
                    var cats: Set<AppLogCategory> = []
                    for cat in AppLogCategory.allCases {
                        if Self.asciiCaseInsensitiveContains(cat.rawValue, loweredNeedle: lowered)
                            || Self.asciiCaseInsensitiveContains(cat.displayName, loweredNeedle: lowered) {
                            cats.insert(cat)
                        }
                    }
                    matchingCategories = cats

                    var levels: Set<AppLogLevel> = []
                    for lvl in AppLogLevel.allCases {
                        if Self.asciiCaseInsensitiveContains(lvl.shortCode, loweredNeedle: lowered)
                            || Self.asciiCaseInsensitiveContains(lvl.displayName, loweredNeedle: lowered) {
                            levels.insert(lvl)
                        }
                    }
                    matchingLevels = levels
                } else {
                    loweredASCIINeedle = nil
                    var cats: Set<AppLogCategory> = []
                    for cat in AppLogCategory.allCases {
                        if cat.rawValue.range(of: trimmedQuery, options: .caseInsensitive) != nil
                            || cat.displayName.range(of: trimmedQuery, options: .caseInsensitive) != nil {
                            cats.insert(cat)
                        }
                    }
                    matchingCategories = cats

                    var levels: Set<AppLogLevel> = []
                    for lvl in AppLogLevel.allCases {
                        if lvl.shortCode.range(of: trimmedQuery, options: .caseInsensitive) != nil
                            || lvl.displayName.range(of: trimmedQuery, options: .caseInsensitive) != nil {
                            levels.insert(lvl)
                        }
                    }
                    matchingLevels = levels
                }
            } else {
                loweredASCIINeedle = nil
                matchingCategories = []
                matchingLevels = []
            }

            let hasCategoryMatches = !matchingCategories.isEmpty
            let hasLevelMatches = !matchingLevels.isEmpty

            var result: [AppLogEntry] = []
            result.reserveCapacity(snapshot.entries.count)

            for entry in snapshot.entries.reversed() {
                if let minDisplayLevel, entry.level < minDisplayLevel {
                    continue
                }
                if let categoryFilter, entry.category != categoryFilter {
                    continue
                }
                if hasQuery {
                    let metaMatched = (hasCategoryMatches && matchingCategories.contains(entry.category))
                        || (hasLevelMatches && matchingLevels.contains(entry.level))
                    if !metaMatched {
                        let textMatched: Bool
                        if let lowered = loweredASCIINeedle {
                            textMatched = Self.asciiCaseInsensitiveContains(entry.message, loweredNeedle: lowered)
                                || Self.asciiCaseInsensitiveContains(entry.source, loweredNeedle: lowered)
                        } else {
                            textMatched = entry.message.range(of: trimmedQuery, options: .caseInsensitive) != nil
                                || entry.source.range(of: trimmedQuery, options: .caseInsensitive) != nil
                        }
                        if !textMatched {
                            continue
                        }
                    }
                }
                result.append(entry)
            }
            nextEntries = result
        }

        if let currentSelected = selectedEntryID,
           !nextEntries.contains(where: { $0.id == currentSelected }) {
            selectedEntryID = nil
        }

        if Self.areEntryListsEquivalent(cachedFilteredEntries, nextEntries) {
            return
        }
        cachedFilteredEntries = nextEntries
        filterRevision &+= 1
    }

    @inline(__always)
    private nonisolated static func asciiLower(_ byte: UInt8) -> UInt8 {
        (byte >= 0x41 && byte <= 0x5A) ? (byte &+ 32) : byte
    }

    /// Zero-ICU UTF-8 byte matcher for pure-ASCII case-insensitive substring queries.
    /// UTF-8 guarantees no multi-byte sequence contains bytes < 0x80, so ASCII byte matching
    /// is 100% safe across mixed ASCII/CJK/emoji strings.
    internal nonisolated static func asciiCaseInsensitiveContains(
        _ haystack: String,
        loweredNeedle: [UInt8]
    ) -> Bool {
        let needleCount = loweredNeedle.count
        if needleCount == 0 { return true }

        func scan(_ buffer: UnsafeBufferPointer<UInt8>) -> Bool {
            let haystackCount = buffer.count
            guard haystackCount >= needleCount, let base = buffer.baseAddress else {
                return false
            }
            let firstLower = loweredNeedle[0]
            let firstUpper: UInt8 = (firstLower >= 0x61 && firstLower <= 0x7A) ? (firstLower &- 32) : firstLower
            let lastStart = haystackCount - needleCount

            var i = 0
            while i <= lastStart {
                let b = base[i]
                if b == firstLower || b == firstUpper {
                    var j = 1
                    while j < needleCount {
                        if asciiLower(base[i &+ j]) != loweredNeedle[j] {
                            break
                        }
                        j &+= 1
                    }
                    if j == needleCount {
                        return true
                    }
                }
                i &+= 1
            }
            return false
        }

        if let matched = haystack.utf8.withContiguousStorageIfAvailable(scan) {
            return matched
        }
        let copied = Array(haystack.utf8)
        return copied.withUnsafeBufferPointer(scan)
    }

    private static func areEntryListsEquivalent(
        _ lhs: [AppLogEntry],
        _ rhs: [AppLogEntry]
    ) -> Bool {
        guard lhs.count == rhs.count else { return false }
        for index in lhs.indices {
            if lhs[index].id != rhs[index].id || lhs[index] != rhs[index] {
                return false
            }
        }
        return true
    }

    public func copySelectedOrVisibleLogs(l10n: L10n? = nil) {
        copyVisibleLogs(l10n: l10n)
    }

    /// Always copies ALL currently visible filtered log entries, regardless of whether a single row is selected.
    public func copyVisibleLogs(l10n: L10n? = nil) {
        let visible = filteredEntries
        guard !visible.isEmpty else { return }
        let plainText = logCenter.exportPlainText(entries: visible)
        lastCopiedPlainText = plainText
        lastCopiedEntryCount = visible.count
        if enableIO {
            writeToPasteboard(plainText)
            let text = (l10n ?? preferencesController.l10n).logsCopiedCountToast(visible.count)
            HimalayaToastCenter.shared.show(text, tone: .success, deduplicationKey: "logs.copy")
        }
        flashActionFeedback(.copied)
    }

    public func copySelectedEntry(l10n: L10n? = nil) {
        guard let selected = selectedEntry else { return }
        copySingleEntry(selected, l10n: l10n)
    }

    public func copySingleEntry(_ entry: AppLogEntry, l10n: L10n? = nil) {
        let plainText = logCenter.exportPlainText(entries: [entry])
        lastCopiedPlainText = plainText
        lastCopiedEntryCount = 1
        if enableIO {
            writeToPasteboard(plainText)
            let text = (l10n ?? preferencesController.l10n).logsCopiedCountToast(1)
            HimalayaToastCenter.shared.show(text, tone: .success, deduplicationKey: "logs.copy")
        }
        flashEntryCopyFeedback(entry.id)
    }

    public func exportVisibleLogs() {
        guard enableIO else { return }
        let visible = filteredEntries
        let plainText = logCenter.exportPlainText(entries: visible)
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "himalaya-logs.txt"
        panel.canCreateDirectories = true
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            Task {
                do {
                    try await Self.writeExportedLogs(plainText, to: url)
                } catch {
                    AppLogCenter.shared.error(
                        category: .storage,
                        source: "LogsViewModel",
                        "Failed exporting logs to \(url.path): \(error.localizedDescription)"
                    )
                }
            }
        }
    }

    /// Writes exported log plain text off `@MainActor` through `AtomicFileStore.writeAtomically`.
    public nonisolated static func writeExportedLogs(_ plainText: String, to url: URL) async throws {
        let payload = Data(plainText.utf8)
        try await Task.detached(priority: .utility) {
            try AtomicFileStore.writeAtomically(payload, to: url, permissions: 0o600)
        }.value
    }

    public func revealLogFile() {
        guard enableIO else { return }
        let fileURL = snapshot.logFileURL
        if FileManager.default.fileExists(atPath: fileURL.path) {
            NSWorkspace.shared.activateFileViewerSelecting([fileURL])
            return
        }
        let parentURL = fileURL.deletingLastPathComponent()
        if FileManager.default.fileExists(atPath: parentURL.path) {
            NSWorkspace.shared.activateFileViewerSelecting([parentURL])
        }
    }

    // MARK: - Observer Lifecycle

    public func startObserving() {
        guard enableIO else { return }
        let alreadyObserving = observerTokenLock.withLock { $0 != nil }
        guard !alreadyObserving else { return }

        let token = logCenter.addObserver { [weak self] in
            Task { @MainActor [weak self] in
                self?.handleLogCenterDidChange()
            }
        }
        observerTokenLock.withLock { $0 = token }
    }

    private func handleLogCenterDidChange() {
        guard enableIO else { return }
        guard visibilityState == .visible else {
            pendingRefreshState = .pending
            return
        }
        pendingRefreshState = .pending
        guard throttleRefreshTask == nil else { return }

        let task = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(100))
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            self.throttleRefreshTask = nil
            self.setManagedTask(nil, for: .throttleRefresh)
            guard self.visibilityState == .visible else { return }
            if self.pendingRefreshState == .pending {
                self.pendingRefreshState = .none
                self.refreshSnapshot()
            }
        }
        throttleRefreshTask = task
        setManagedTask(task, for: .throttleRefresh)
    }

    private func rebuildTimestampCache(for entries: [AppLogEntry]) {
        if entries.isEmpty {
            formattedTimestampCache.removeAll(keepingCapacity: true)
            return
        }
        var nextCache: [UInt64: String] = [:]
        nextCache.reserveCapacity(entries.count)
        let calendar = Calendar.current
        for entry in entries {
            if let existing = formattedTimestampCache[entry.id] {
                nextCache[entry.id] = existing
            } else {
                nextCache[entry.id] = Self.formatTimestamp(entry.timestamp, calendar: calendar)
            }
        }
        formattedTimestampCache = nextCache
    }

    private static func formatTimestamp(_ date: Date, calendar: Calendar) -> String {
        let comps = calendar.dateComponents([.hour, .minute, .second, .nanosecond], from: date)
        let hour = comps.hour ?? 0
        let minute = comps.minute ?? 0
        let second = comps.second ?? 0
        let millis = max(0, min(999, (comps.nanosecond ?? 0) / 1_000_000))
        return String(format: "%02d:%02d:%02d.%03d", hour, minute, second, millis)
    }

    public nonisolated func stopObserving() {
        let token = observerTokenLock.withLock { current -> UUID? in
            let existing = current
            current = nil
            return existing
        }
        if let token {
            logCenter.removeObserver(token)
        }
    }

    // MARK: - Sample Data for Zero-IO Previews, Snapshots & GUI Smoke (45 entries to ensure vertical overflow)

    public static func makeSampleSnapshot(
        minimumLevel: AppLogLevel = .info,
        logFileURL: URL = AppSupportPaths().appLogURL,
        evictedCount: UInt64 = 18
    ) -> AppLogSnapshot {
        let baseDate = Date(timeIntervalSince1970: 1_764_510_120)
        let templates: [(AppLogLevel, AppLogCategory, String, String)] = [
            (.info, .app, "HimalayaApp", "Application launched (version=2.0, logLevel=Info)"),
            (.info, .proxy, "ProxyHubViewModel", "Loaded external proxy preset Clash Verge (127.0.0.1:7897, mode=mixed)"),
            (.info, .proxy, "ProxyHealthProbe", "Proxy health probe passed: 127.0.0.1:7897 (latency=14ms, socks5=true, http=true)"),
            (.info, .diagnostics, "NetworkDiagnosticsService", "Probe 1/5 localProxyHandshake passed (SOCKS5 + HTTP, 14ms)"),
            (.info, .diagnostics, "NetworkDiagnosticsService", "Probe 2/5 egressGeo completed (region=US, latency=118ms)"),
            (.info, .diagnostics, "NetworkDiagnosticsService", "Probe 3/5 upstreamTLS passed (generate_204=204, TLS handshake OK, 142ms)"),
            (.info, .diagnostics, "NetworkDiagnosticsService", "Probe 4/5 dnsAndProtocolPolicy passed (4/4 checks: socks5h, QUIC off, WebRTC off, NO_PROXY clean)"),
            (.info, .diagnostics, "NetworkDiagnosticsService", "Probe 5/5 singleInstance passed (no conflicting Antigravity process detected)"),
            (.info, .antigravity, "AntigravityViewModel", "Pre-launch gate passed (verdict=ready); launching original Antigravity.app directly with Chromium flags"),
            (.debug, .storage, "AppPreferencesController", "Persisted preferences.json atomically (permissions=0600)"),
            (.warning, .diagnostics, "NetworkDiagnosticsService", "Egress region hint: verify node availability before session"),
            (.info, .system, "SystemBridge", "Verified launch-at-login registration state"),
            (.info, .antigravity, "DirectOriginalEngine", "Prepared zero-modify direct launch plan (4 Chromium flags, 8 POSIX proxy env vars)"),
            (.warning, .proxy, "ProxyHealthProbe", "Transient latency spike on 127.0.0.1:7897 (latency=224ms)"),
            (.error, .proxy, "ProxyHealthProbe", "Probe timed out on 127.0.0.1:7897 after 1500ms (SOCKS5 handshake unreachable)")
        ]

        var entries: [AppLogEntry] = []
        entries.reserveCapacity(45)
        for index in 0..<45 {
            let tpl = templates[index % templates.count]
            let batch = index / templates.count + 1
            let suffix = batch > 1 ? " [seq #\(index + 1)]" : ""
            entries.append(
                AppLogEntry(
                    id: UInt64(101 + index),
                    timestamp: baseDate.addingTimeInterval(Double(index) * 1.137),
                    level: tpl.0,
                    category: tpl.1,
                    source: tpl.2,
                    message: "\(tpl.3)\(suffix)"
                )
            )
        }

        let totalWritten = UInt64(entries.count) + evictedCount
        return AppLogSnapshot(
            entries: entries,
            capacity: 2000,
            totalWritten: totalWritten,
            evictedCount: evictedCount,
            minimumLevel: minimumLevel,
            revision: 1,
            logFileURL: logFileURL
        )
    }

    // MARK: - Private Helpers

    private func writeToPasteboard(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    private func flashActionFeedback(_ feedback: LogsActionFeedback) {
        actionFeedbackTask?.cancel()
        actionFeedback = feedback
        let task = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(1200))
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            self.actionFeedbackTask = nil
            self.setManagedTask(nil, for: .actionFeedback)
            if self.actionFeedback == feedback {
                self.actionFeedback = .idle
            }
        }
        actionFeedbackTask = task
        setManagedTask(task, for: .actionFeedback)
    }

    private func flashEntryCopyFeedback(_ entryID: UInt64) {
        entryCopyFeedbackTask?.cancel()
        entryCopyFeedback = .copied(entryID)
        let task = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(1200))
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            self.entryCopyFeedbackTask = nil
            self.setManagedTask(nil, for: .entryCopyFeedback)
            if self.entryCopyFeedback == .copied(entryID) {
                self.entryCopyFeedback = .idle
            }
        }
        entryCopyFeedbackTask = task
        setManagedTask(task, for: .entryCopyFeedback)
    }
}

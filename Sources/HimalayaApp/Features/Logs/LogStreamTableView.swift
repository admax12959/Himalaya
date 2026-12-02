import AppKit
import Foundation
import HimalayaCore
import HimalayaDesign
import QuartzCore
import SwiftUI

/// Native AppKit `NSScrollView` + `NSTableView` virtualized log stream view.
/// Fixed row height (`52pt`), zero-animation incremental row-0 updates, `2.0pt` auto-follow pin threshold,
/// zero clipboard mutation on row click, and 100% dynamic `HimalayaTheme`/`HimalayaColor` palette.
struct LogStreamTableView: NSViewRepresentable {
    let entries: [AppLogEntry]
    let filterRevision: UInt64
    let filterResetToken: UInt64
    let scrollToTopToken: UInt64
    let selectedEntryID: UInt64?
    let theme: HimalayaTheme
    let isWindowActive: Bool
    let copiedEntryID: UInt64?
    let l10n: L10n
    let formattedTimeFor: @MainActor (AppLogEntry) -> String
    let onSelectEntry: @MainActor (UInt64?) -> Void
    let onCopyEntry: @MainActor (AppLogEntry) -> Void
    let onScrollFollowChanged: @MainActor (Bool) -> Void
    let onNewEntriesWhilePaused: @MainActor (Int) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            entries: entries,
            filterRevision: filterRevision,
            filterResetToken: filterResetToken,
            scrollToTopToken: scrollToTopToken,
            selectedEntryID: selectedEntryID,
            theme: theme,
            isWindowActive: isWindowActive,
            copiedEntryID: copiedEntryID,
            l10n: l10n,
            formattedTimeFor: formattedTimeFor,
            onSelectEntry: onSelectEntry,
            onCopyEntry: onCopyEntry,
            onScrollFollowChanged: onScrollFollowChanged,
            onNewEntriesWhilePaused: onNewEntriesWhilePaused
        )
    }

    func makeNSView(context: Context) -> LogStreamScrollView {
        let scrollView = LogStreamScrollView(frame: NSRect(x: 0, y: 0, width: 600, height: 320))
        scrollView.identifier = NSUserInterfaceItemIdentifier("logs.stream.scrollView")
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false
        scrollView.backgroundColor = .clear
        scrollView.contentView.drawsBackground = false
        scrollView.contentView.postsBoundsChangedNotifications = true
        scrollView.appearance = NSAppearance(named: theme.isDark ? .darkAqua : .aqua)
        HimalayaOverlayScroller.enforce(on: scrollView, hidden: false)

        let tableView = LogStreamNSTableView(frame: scrollView.bounds)
        tableView.style = .plain
        tableView.headerView = nil
        tableView.backgroundColor = .clear
        tableView.selectionHighlightStyle = .none
        tableView.intercellSpacing = .zero
        tableView.usesAutomaticRowHeights = false
        tableView.rowSizeStyle = .custom
        tableView.rowHeight = LogStreamMetrics.fixedRowHeight
        tableView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        tableView.allowsMultipleSelection = false
        tableView.allowsEmptySelection = true
        tableView.allowsColumnReordering = false
        tableView.allowsColumnResizing = false
        tableView.allowsColumnSelection = false
        tableView.usesAlternatingRowBackgroundColors = false
        tableView.gridStyleMask = []
        tableView.focusRingType = .none

        let column = NSTableColumn(identifier: .logEntryColumn)
        column.resizingMask = .autoresizingMask
        column.isEditable = false
        column.minWidth = 120
        column.width = max(120, scrollView.contentSize.width)
        tableView.addTableColumn(column)

        let coordinator = context.coordinator
        tableView.dataSource = coordinator
        tableView.delegate = coordinator
        tableView.target = coordinator
        tableView.action = #selector(Coordinator.handleRowClick(_:))
        tableView.onCopySelectedRow = { [weak coordinator] in
            coordinator?.copySelectedRow()
        }
        tableView.onClearSelection = { [weak coordinator] in
            coordinator?.clearSelectionFromKeyboard()
        }
        tableView.onHoverRowChanged = { [weak coordinator] oldRow, newRow in
            coordinator?.handleHoverRowChanged(from: oldRow, to: newRow)
        }
        tableView.contextMenuProvider = { [weak coordinator] row in
            coordinator?.makeContextMenu(forRow: row)
        }

        scrollView.documentView = tableView
        coordinator.attach(scrollView: scrollView, tableView: tableView)

        tableView.reloadData()
        scrollView.syncColumnWidthIfNeeded()
        coordinator.syncInitialSelection()
        return scrollView
    }

    func updateNSView(_ scrollView: LogStreamScrollView, context: Context) {
        context.coordinator.update(
            entries: entries,
            filterRevision: filterRevision,
            filterResetToken: filterResetToken,
            scrollToTopToken: scrollToTopToken,
            selectedEntryID: selectedEntryID,
            theme: theme,
            isWindowActive: isWindowActive,
            copiedEntryID: copiedEntryID,
            l10n: l10n,
            formattedTimeFor: formattedTimeFor,
            onSelectEntry: onSelectEntry,
            onCopyEntry: onCopyEntry,
            onScrollFollowChanged: onScrollFollowChanged,
            onNewEntriesWhilePaused: onNewEntriesWhilePaused,
            scrollView: scrollView
        )
    }

    // MARK: - Coordinator

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        private var entries: [AppLogEntry]
        private var entryIndexByID: [UInt64: Int]
        private var lastFilterRevision: UInt64
        private var lastFilterResetToken: UInt64
        private var lastScrollToTopToken: UInt64
        private var lastSelectedEntryID: UInt64?
        private var lastTheme: HimalayaTheme
        private var lastIsWindowActive: Bool
        private var lastCopiedEntryID: UInt64?
        private var lastLanguage: ResolvedLanguage
        private var l10n: L10n
        private var formattedTimeFor: @MainActor (AppLogEntry) -> String
        private var onSelectEntry: @MainActor (UInt64?) -> Void
        private var onCopyEntry: @MainActor (AppLogEntry) -> Void
        private var onScrollFollowChanged: @MainActor (Bool) -> Void
        private var onNewEntriesWhilePaused: @MainActor (Int) -> Void

        private weak var scrollView: LogStreamScrollView?
        private weak var tableView: LogStreamNSTableView?
        private var lastSelectedRow: Int = -1
        private var lastReportedAtTop: Bool = true
        private var isSyncingSelectionProgrammatically = false
        private var isAdjustingScrollProgrammatically = false
        private var isObservingScrollerStyle = false
        private var isObservingBoundsChanges = false
        private var contextMenuTargetEntryID: UInt64?

        private struct IncrementalHeadUpdate {
            let insertedCount: Int
            let removedTailCount: Int
        }

        /// Strict 2.0pt auto-follow anchor threshold (`DESIGN.md` §8.1).
        private static let topPinThreshold: CGFloat = 2.0
        private static let maxIncrementalInsertDelta: Int = 64

        init(
            entries: [AppLogEntry],
            filterRevision: UInt64,
            filterResetToken: UInt64,
            scrollToTopToken: UInt64,
            selectedEntryID: UInt64?,
            theme: HimalayaTheme,
            isWindowActive: Bool,
            copiedEntryID: UInt64?,
            l10n: L10n,
            formattedTimeFor: @escaping @MainActor (AppLogEntry) -> String,
            onSelectEntry: @escaping @MainActor (UInt64?) -> Void,
            onCopyEntry: @escaping @MainActor (AppLogEntry) -> Void,
            onScrollFollowChanged: @escaping @MainActor (Bool) -> Void,
            onNewEntriesWhilePaused: @escaping @MainActor (Int) -> Void
        ) {
            self.entries = entries
            self.entryIndexByID = Self.buildIndexMap(for: entries)
            self.lastFilterRevision = filterRevision
            self.lastFilterResetToken = filterResetToken
            self.lastScrollToTopToken = scrollToTopToken
            self.lastSelectedEntryID = selectedEntryID
            self.lastTheme = theme
            self.lastIsWindowActive = isWindowActive
            self.lastCopiedEntryID = copiedEntryID
            self.lastLanguage = l10n.lang
            self.l10n = l10n
            self.formattedTimeFor = formattedTimeFor
            self.onSelectEntry = onSelectEntry
            self.onCopyEntry = onCopyEntry
            self.onScrollFollowChanged = onScrollFollowChanged
            self.onNewEntriesWhilePaused = onNewEntriesWhilePaused
            super.init()
        }

        deinit {
            NotificationCenter.default.removeObserver(self)
        }

        fileprivate func attach(scrollView: LogStreamScrollView, tableView: LogStreamNSTableView) {
            self.scrollView = scrollView
            self.tableView = tableView
            scrollView.contentView.postsBoundsChangedNotifications = true
            startObservingScrollerStyleChanges()
            startObservingContentBoundsChanges(clipView: scrollView.contentView)
            HimalayaOverlayScroller.enforce(on: scrollView, hidden: false)
        }

        fileprivate func syncInitialSelection() {
            guard let tableView else { return }
            applySelectionFromModel(lastSelectedEntryID, on: tableView)
        }

        func update(
            entries: [AppLogEntry],
            filterRevision: UInt64,
            filterResetToken: UInt64,
            scrollToTopToken: UInt64,
            selectedEntryID: UInt64?,
            theme: HimalayaTheme,
            isWindowActive: Bool,
            copiedEntryID: UInt64?,
            l10n: L10n,
            formattedTimeFor: @escaping @MainActor (AppLogEntry) -> String,
            onSelectEntry: @escaping @MainActor (UInt64?) -> Void,
            onCopyEntry: @escaping @MainActor (AppLogEntry) -> Void,
            onScrollFollowChanged: @escaping @MainActor (Bool) -> Void,
            onNewEntriesWhilePaused: @escaping @MainActor (Int) -> Void,
            scrollView: LogStreamScrollView
        ) {
            self.formattedTimeFor = formattedTimeFor
            self.onSelectEntry = onSelectEntry
            self.onCopyEntry = onCopyEntry
            self.onScrollFollowChanged = onScrollFollowChanged
            self.onNewEntriesWhilePaused = onNewEntriesWhilePaused
            self.l10n = l10n

            HimalayaOverlayScroller.enforce(on: scrollView, hidden: false)

            guard let tableView else { return }

            let dataChanged = lastFilterRevision != filterRevision || self.entries.count != entries.count
            let filterResetRequested = lastFilterResetToken != filterResetToken
            let scrollToTopRequested = lastScrollToTopToken != scrollToTopToken
            let themeChanged = lastTheme != theme
            let activeStateChanged = lastIsWindowActive != isWindowActive
            let languageChanged = lastLanguage != l10n.lang

            lastFilterResetToken = filterResetToken
            lastScrollToTopToken = scrollToTopToken

            if themeChanged {
                scrollView.appearance = NSAppearance(named: theme.isDark ? .darkAqua : .aqua)
            }

            if dataChanged && !filterResetRequested && !themeChanged && !languageChanged,
               let incremental = Self.detectIncrementalHeadUpdate(oldEntries: self.entries, newEntries: entries) {
                self.lastIsWindowActive = isWindowActive
                applyIncrementalHeadUpdate(
                    incremental,
                    newEntries: entries,
                    filterRevision: filterRevision,
                    selectedEntryID: selectedEntryID,
                    copiedEntryID: copiedEntryID,
                    scrollView: scrollView,
                    tableView: tableView
                )
                if scrollToTopRequested {
                    scrollToTopAndResumeFollow(scrollView: scrollView)
                }
                return
            }

            if dataChanged || themeChanged || languageChanged {
                self.entries = entries
                if dataChanged {
                    self.entryIndexByID = Self.buildIndexMap(for: entries)
                }
                self.lastFilterRevision = filterRevision
                self.lastTheme = theme
                self.lastIsWindowActive = isWindowActive
                self.lastLanguage = l10n.lang
                self.lastCopiedEntryID = copiedEntryID
                self.lastSelectedEntryID = selectedEntryID

                tableView.resetHoveredRow()
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                tableView.reloadData()
                CATransaction.commit()

                applySelectionFromModel(selectedEntryID, on: tableView)

                if filterResetRequested || scrollToTopRequested {
                    scrollToTopAndResumeFollow(scrollView: scrollView)
                }
                tableView.refreshHoverForCurrentMouseLocation()
                return
            }

            if activeStateChanged {
                self.lastIsWindowActive = isWindowActive
                refreshVisibleInteractiveStates(tableView: tableView)
            }

            if lastSelectedEntryID != selectedEntryID {
                lastSelectedEntryID = selectedEntryID
                applySelectionFromModel(selectedEntryID, on: tableView)
            }

            if lastCopiedEntryID != copiedEntryID {
                let previousCopiedID = lastCopiedEntryID
                lastCopiedEntryID = copiedEntryID

                if let previousCopiedID, let oldRow = entryIndexByID[previousCopiedID] {
                    refreshVisualState(forRow: oldRow)
                }
                if let copiedEntryID, let newRow = entryIndexByID[copiedEntryID] {
                    refreshVisualState(forRow: newRow)
                }
            }

            if filterResetRequested || scrollToTopRequested {
                scrollToTopAndResumeFollow(scrollView: scrollView)
            }
        }

        private func scrollToTopAndResumeFollow(scrollView: LogStreamScrollView) {
            let clipView = scrollView.contentView
            isAdjustingScrollProgrammatically = true
            clipView.scroll(to: NSPoint(x: clipView.bounds.origin.x, y: 0))
            scrollView.reflectScrolledClipView(clipView)
            isAdjustingScrollProgrammatically = false
            lastReportedAtTop = true
            onScrollFollowChanged(true)
        }

        private func applyIncrementalHeadUpdate(
            _ incremental: IncrementalHeadUpdate,
            newEntries: [AppLogEntry],
            filterRevision: UInt64,
            selectedEntryID: UInt64?,
            copiedEntryID: UInt64?,
            scrollView: LogStreamScrollView,
            tableView: LogStreamNSTableView
        ) {
            let oldCount = self.entries.count
            let oldCopiedID = self.lastCopiedEntryID
            let clipView = scrollView.contentView
            let currentScrollY = clipView.bounds.origin.y
            let isPinnedToTop = currentScrollY <= Self.topPinThreshold

            self.entries = newEntries
            self.entryIndexByID = Self.buildIndexMap(for: newEntries)
            self.lastFilterRevision = filterRevision
            self.lastCopiedEntryID = copiedEntryID
            self.lastSelectedEntryID = selectedEntryID

            isAdjustingScrollProgrammatically = true
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            NSAnimationContext.beginGrouping()
            NSAnimationContext.current.duration = 0
            tableView.beginUpdates()
            if incremental.removedTailCount > 0 {
                let tailStart = oldCount - incremental.removedTailCount
                tableView.removeRows(
                    at: IndexSet(integersIn: tailStart..<oldCount),
                    withAnimation: []
                )
            }
            tableView.insertRows(
                at: IndexSet(integersIn: 0..<incremental.insertedCount),
                withAnimation: []
            )
            tableView.endUpdates()
            NSAnimationContext.endGrouping()
            CATransaction.commit()

            // Former row 0 is now at row `insertedCount` and requires its top separator hairline.
            if let shiftedTopCell = tableView.view(
                atColumn: 0,
                row: incremental.insertedCount,
                makeIfNecessary: false
            ) as? LogEntryTableCellView {
                shiftedTopCell.setShowTopDivider(true)
            }

            if isPinnedToTop {
                if abs(clipView.bounds.origin.y) > 0.5 {
                    clipView.scroll(to: NSPoint(x: clipView.bounds.origin.x, y: 0))
                    scrollView.reflectScrolledClipView(clipView)
                }
                isAdjustingScrollProgrammatically = false
                if !lastReportedAtTop {
                    lastReportedAtTop = true
                    onScrollFollowChanged(true)
                }
            } else {
                let insertedHeight = CGFloat(incremental.insertedCount) * tableView.rowHeight
                let maxScrollY = max(0, tableView.bounds.height - clipView.bounds.height)
                let targetY = min(maxScrollY, max(currentScrollY, currentScrollY + insertedHeight))
                clipView.scroll(to: NSPoint(x: clipView.bounds.origin.x, y: targetY))
                scrollView.reflectScrolledClipView(clipView)
                isAdjustingScrollProgrammatically = false
                lastReportedAtTop = false
                onNewEntriesWhilePaused(incremental.insertedCount)
            }

            applySelectionFromModel(selectedEntryID, on: tableView)

            if oldCopiedID != copiedEntryID {
                if let oldCopiedID, let oldRow = entryIndexByID[oldCopiedID] {
                    refreshVisualState(forRow: oldRow)
                }
                if let copiedEntryID, let newRow = entryIndexByID[copiedEntryID] {
                    refreshVisualState(forRow: newRow)
                }
            }

            tableView.refreshHoverForCurrentMouseLocation()
        }

        private func applySelectionFromModel(_ entryID: UInt64?, on tableView: LogStreamNSTableView) {
            isSyncingSelectionProgrammatically = true
            defer { isSyncingSelectionProgrammatically = false }

            let oldRow = lastSelectedRow
            if let entryID, let targetRow = entryIndexByID[entryID] {
                if tableView.selectedRow != targetRow {
                    tableView.selectRowIndexes(IndexSet(integer: targetRow), byExtendingSelection: false)
                }
                lastSelectedRow = targetRow
            } else {
                if tableView.selectedRow != -1 {
                    tableView.deselectAll(nil)
                }
                lastSelectedRow = -1
            }

            if oldRow != lastSelectedRow {
                refreshVisualState(forRow: oldRow)
                refreshVisualState(forRow: lastSelectedRow)
            }
        }

        private static func detectIncrementalHeadUpdate(
            oldEntries: [AppLogEntry],
            newEntries: [AppLogEntry]
        ) -> IncrementalHeadUpdate? {
            guard let oldHeadID = oldEntries.first?.id,
                  !newEntries.isEmpty else {
                return nil
            }
            let maxDelta = min(maxIncrementalInsertDelta, newEntries.count - 1)
            guard maxDelta >= 1 else { return nil }

            var foundDelta: Int?
            for index in 1...maxDelta where newEntries[index].id == oldHeadID {
                foundDelta = index
                break
            }
            guard let delta = foundDelta else { return nil }

            let overlapCount = newEntries.count - delta
            guard overlapCount > 0, overlapCount <= oldEntries.count else {
                return nil
            }

            for i in 0..<overlapCount {
                guard newEntries[delta + i].id == oldEntries[i].id else {
                    return nil
                }
            }

            return IncrementalHeadUpdate(
                insertedCount: delta,
                removedTailCount: oldEntries.count - overlapCount
            )
        }

        // MARK: - NSTableViewDataSource

        func numberOfRows(in tableView: NSTableView) -> Int {
            entries.count
        }

        // MARK: - NSTableViewDelegate

        func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
            LogStreamMetrics.fixedRowHeight
        }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard row >= 0, row < entries.count else { return nil }
            let entry = entries[row]

            let cell: LogEntryTableCellView
            if let reused = tableView.makeView(withIdentifier: .logEntryCell, owner: self) as? LogEntryTableCellView {
                cell = reused
            } else {
                cell = LogEntryTableCellView(frame: .zero)
                cell.identifier = .logEntryCell
            }

            let isHovered = (tableView as? LogStreamNSTableView)?.hoveredRow == row
            let isSelected = tableView.selectedRow == row
            let isCopied = lastCopiedEntryID == entry.id

            cell.configure(
                entry: entry,
                formattedTime: formattedTimeFor(entry),
                categoryLabel: l10n.logCategoryName(entry.category),
                copyTooltip: l10n.logsCopyEntry,
                showTopDivider: row > 0,
                theme: lastTheme,
                isWindowActive: lastIsWindowActive,
                isCopied: isCopied,
                isHovered: isHovered,
                isSelected: isSelected
            ) { [weak self] entryID in
                self?.copyEntryByID(entryID)
            }
            return cell
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard let tableView else { return }
            let oldRow = lastSelectedRow
            let newRow = tableView.selectedRow
            lastSelectedRow = newRow

            if oldRow != newRow {
                refreshVisualState(forRow: oldRow)
                refreshVisualState(forRow: newRow)
            }

            guard !isSyncingSelectionProgrammatically else { return }
            let nextID: UInt64? = (newRow >= 0 && newRow < entries.count) ? entries[newRow].id : nil
            if lastSelectedEntryID != nextID {
                lastSelectedEntryID = nextID
                onSelectEntry(nextID)
            }
        }

        // MARK: - Interactions (Zero Clipboard Overwrite on Row Click)

        @objc
        func handleRowClick(_ sender: Any?) {
            guard let tableView else { return }
            let clickedRow = tableView.clickedRow
            guard clickedRow >= 0, clickedRow < entries.count else { return }

            if tableView.selectedRow != clickedRow {
                tableView.selectRowIndexes(IndexSet(integer: clickedRow), byExtendingSelection: false)
            } else {
                let entryID = entries[clickedRow].id
                if lastSelectedEntryID != entryID {
                    lastSelectedEntryID = entryID
                    onSelectEntry(entryID)
                }
            }
        }

        func clearSelectionFromKeyboard() {
            guard let tableView, tableView.selectedRow >= 0 else { return }
            tableView.deselectAll(nil)
            lastSelectedRow = -1
            if lastSelectedEntryID != nil {
                lastSelectedEntryID = nil
                onSelectEntry(nil)
            }
        }

        func copySelectedRow() {
            guard let tableView else { return }
            let row = tableView.selectedRow
            guard row >= 0, row < entries.count else { return }

            let entry = entries[row]
            HimalayaHaptics.tap()
            onCopyEntry(entry)
        }

        private func copyEntryByID(_ entryID: UInt64) {
            guard let row = entryIndexByID[entryID], row < entries.count else { return }
            let entry = entries[row]
            HimalayaHaptics.tap()
            onCopyEntry(entry)
        }

        func makeContextMenu(forRow row: Int) -> NSMenu? {
            guard row >= 0, row < entries.count else { return nil }
            contextMenuTargetEntryID = entries[row].id
            let menu = NSMenu()
            let copyItem = NSMenuItem(
                title: l10n.logsCopyEntry,
                action: #selector(handleContextMenuCopy(_:)),
                keyEquivalent: ""
            )
            copyItem.target = self
            menu.addItem(copyItem)
            return menu
        }

        @objc
        private func handleContextMenuCopy(_ sender: Any?) {
            guard let targetID = contextMenuTargetEntryID else { return }
            copyEntryByID(targetID)
        }

        func handleHoverRowChanged(from oldRow: Int, to newRow: Int) {
            refreshVisualState(forRow: oldRow)
            refreshVisualState(forRow: newRow)
        }

        // MARK: - Private Helpers

        private func refreshVisibleInteractiveStates(tableView: LogStreamNSTableView) {
            let visible = tableView.rows(in: tableView.visibleRect)
            guard visible.location != NSNotFound, visible.length > 0 else { return }
            let upper = min(entries.count, visible.location + visible.length)
            for row in visible.location..<upper {
                refreshVisualState(forRow: row)
            }
        }

        private func refreshVisualState(forRow row: Int) {
            guard let tableView,
                  row >= 0,
                  row < entries.count,
                  let cell = tableView.view(atColumn: 0, row: row, makeIfNecessary: false) as? LogEntryTableCellView else {
                return
            }
            let entry = entries[row]
            cell.applyInteractiveState(
                theme: lastTheme,
                isWindowActive: lastIsWindowActive,
                isCopied: lastCopiedEntryID == entry.id,
                isHovered: tableView.hoveredRow == row,
                isSelected: tableView.selectedRow == row
            )
        }

        private func startObservingScrollerStyleChanges() {
            guard !isObservingScrollerStyle else { return }
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handlePreferredScrollerStyleDidChange(_:)),
                name: NSScroller.preferredScrollerStyleDidChangeNotification,
                object: nil
            )
            isObservingScrollerStyle = true
        }

        private func startObservingContentBoundsChanges(clipView: NSClipView) {
            guard !isObservingBoundsChanges else { return }
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleContentBoundsDidChange(_:)),
                name: NSView.boundsDidChangeNotification,
                object: clipView
            )
            isObservingBoundsChanges = true
        }

        @objc
        private nonisolated func handleContentBoundsDidChange(_ notification: Notification) {
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self.processContentBoundsChange()
                }
            } else {
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated {
                        self?.processContentBoundsChange()
                    }
                }
            }
        }

        private func processContentBoundsChange() {
            tableView?.refreshHoverForCurrentMouseLocation()
            guard !isAdjustingScrollProgrammatically, let scrollView else { return }
            let isAtTop = scrollView.contentView.bounds.origin.y <= Self.topPinThreshold
            if isAtTop != lastReportedAtTop {
                lastReportedAtTop = isAtTop
                onScrollFollowChanged(isAtTop)
            }
        }

        @objc
        private nonisolated func handlePreferredScrollerStyleDidChange(_ notification: Notification) {
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    enforceOverlayScroller()
                }
            }
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    self?.enforceOverlayScroller()
                }
            }
        }

        private func enforceOverlayScroller() {
            guard let scrollView else { return }
            HimalayaOverlayScroller.enforce(on: scrollView, hidden: false)
        }

        private static func buildIndexMap(for entries: [AppLogEntry]) -> [UInt64: Int] {
            var map: [UInt64: Int] = [:]
            map.reserveCapacity(entries.count)
            for (index, entry) in entries.enumerated() {
                map[entry.id] = index
            }
            return map
        }
    }
}

// MARK: - AppKit Scroll & Table Subclasses

private enum LogStreamMetrics {
    static let fixedRowHeight: CGFloat = 52
}

@MainActor
final class LogStreamScrollView: NSScrollView {
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        HimalayaOverlayScroller.enforce(on: self, hidden: false)
    }

    override func layout() {
        super.layout()
        HimalayaOverlayScroller.enforce(on: self, hidden: false)
        syncColumnWidthIfNeeded()
    }

    func syncColumnWidthIfNeeded() {
        guard let tableView = documentView as? NSTableView,
              let column = tableView.tableColumns.first else {
            return
        }
        let targetWidth = contentSize.width
        guard targetWidth > 1 else { return }

        if abs(column.width - targetWidth) > 0.5 {
            column.width = targetWidth
            var tableFrame = tableView.frame
            tableFrame.size.width = targetWidth
            tableView.frame = tableFrame
        }
    }
}

@MainActor
private final class LogStreamNSTableView: NSTableView {
    var onCopySelectedRow: (@MainActor () -> Void)?
    var onClearSelection: (@MainActor () -> Void)?
    var onHoverRowChanged: (@MainActor (Int, Int) -> Void)?
    var contextMenuProvider: (@MainActor (Int) -> NSMenu?)?
    private(set) var hoveredRow: Int = -1
    private var hoverTrackingArea: NSTrackingArea?

    override var acceptsFirstResponder: Bool {
        true
    }

    func resetHoveredRow() {
        hoveredRow = -1
    }

    func refreshHoverForCurrentMouseLocation() {
        guard let window, window.isKeyWindow else {
            updateHoveredRow(to: -1)
            return
        }
        let mouseInWindow = window.mouseLocationOutsideOfEventStream
        let point = convert(mouseInWindow, from: nil)
        guard visibleRect.contains(point) else {
            updateHoveredRow(to: -1)
            return
        }
        updateHoveredRow(to: row(at: point))
    }

    private func updateHoveredRow(to newRow: Int) {
        guard newRow != hoveredRow else { return }
        let oldRow = hoveredRow
        hoveredRow = newRow
        onHoverRowChanged?(oldRow, newRow)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = hoverTrackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        let point = convert(event.locationInWindow, from: nil)
        updateHoveredRow(to: row(at: point))
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        updateHoveredRow(to: -1)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil)
        let row = row(at: point)
        guard row >= 0, row < numberOfRows else { return nil }
        return contextMenuProvider?(row)
    }

    @objc
    func copy(_ sender: Any?) {
        onCopySelectedRow?()
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(copy(_:)) {
            return selectedRow >= 0 && selectedRow < numberOfRows
        }
        return super.validateUserInterfaceItem(item)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if window?.firstResponder === self {
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if flags == .command,
               event.charactersIgnoringModifiers?.lowercased() == "c",
               selectedRow >= 0,
               selectedRow < numberOfRows {
                onCopySelectedRow?()
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        guard HimalayaKeyboardSafety.canHandleCustomKeyEvent() else {
            super.keyDown(with: event)
            return
        }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == .command, event.charactersIgnoringModifiers?.lowercased() == "c" {
            onCopySelectedRow?()
            return
        }
        if event.keyCode == 53, selectedRow >= 0 { // Esc collapses selection / detail bar
            onClearSelection?()
            return
        }
        super.keyDown(with: event)
    }
}

// MARK: - Recycled Native Table Cell View (Explicit Copy Button, Zero Clipboard Write on Row Click)

@MainActor
private final class LogEntryTableCellView: NSTableCellView {
    private let topDivider = NSView()
    private let highlightBackground = NSView()
    private let timestampLabel = NSTextField(labelWithString: "")
    private let badgeContainer = NSView()
    private let badgeLabel = NSTextField(labelWithString: "")
    private let categoryLabel = NSTextField(labelWithString: "")
    private let metaDotLabel = NSTextField(labelWithString: "·")
    private let sourceLabel = NSTextField(labelWithString: "")
    private let messageLabel = NSTextField(labelWithString: "")
    private let copyButton = NSButton(frame: .zero)

    private var currentEntryID: UInt64 = 0
    private var onCopyTap: (@MainActor (UInt64) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupSubviews()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    private func setupSubviews() {
        let noImplicitBackgroundAnimation: [String: any CAAction] = ["backgroundColor": NSNull()]

        topDivider.translatesAutoresizingMaskIntoConstraints = false
        topDivider.wantsLayer = true
        topDivider.layer?.actions = noImplicitBackgroundAnimation

        highlightBackground.translatesAutoresizingMaskIntoConstraints = false
        highlightBackground.wantsLayer = true
        highlightBackground.layer?.cornerRadius = HimalayaRadius.cardInner
        highlightBackground.layer?.cornerCurve = .continuous
        highlightBackground.layer?.actions = noImplicitBackgroundAnimation

        timestampLabel.translatesAutoresizingMaskIntoConstraints = false
        timestampLabel.font = LogStreamAssets.timestampFont
        timestampLabel.lineBreakMode = .byClipping
        timestampLabel.maximumNumberOfLines = 1
        timestampLabel.isEditable = false
        timestampLabel.isSelectable = false
        timestampLabel.drawsBackground = false
        timestampLabel.isBezeled = false

        badgeContainer.translatesAutoresizingMaskIntoConstraints = false
        badgeContainer.wantsLayer = true
        badgeContainer.layer?.cornerRadius = 5
        badgeContainer.layer?.cornerCurve = .continuous
        badgeContainer.layer?.actions = noImplicitBackgroundAnimation

        badgeLabel.translatesAutoresizingMaskIntoConstraints = false
        badgeLabel.font = LogStreamAssets.badgeFont
        badgeLabel.alignment = .center
        badgeLabel.lineBreakMode = .byClipping
        badgeLabel.maximumNumberOfLines = 1
        badgeLabel.isEditable = false
        badgeLabel.isSelectable = false
        badgeLabel.drawsBackground = false
        badgeLabel.isBezeled = false

        categoryLabel.translatesAutoresizingMaskIntoConstraints = false
        categoryLabel.font = LogStreamAssets.categoryFont
        categoryLabel.lineBreakMode = .byTruncatingTail
        categoryLabel.maximumNumberOfLines = 1
        categoryLabel.isEditable = false
        categoryLabel.isSelectable = false
        categoryLabel.drawsBackground = false
        categoryLabel.isBezeled = false
        categoryLabel.setContentHuggingPriority(.required, for: .horizontal)
        categoryLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        metaDotLabel.translatesAutoresizingMaskIntoConstraints = false
        metaDotLabel.font = LogStreamAssets.categoryFont
        metaDotLabel.maximumNumberOfLines = 1
        metaDotLabel.isEditable = false
        metaDotLabel.isSelectable = false
        metaDotLabel.drawsBackground = false
        metaDotLabel.isBezeled = false
        metaDotLabel.setContentHuggingPriority(.required, for: .horizontal)
        metaDotLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        sourceLabel.translatesAutoresizingMaskIntoConstraints = false
        sourceLabel.font = LogStreamAssets.sourceFont
        sourceLabel.lineBreakMode = .byTruncatingTail
        sourceLabel.usesSingleLineMode = true
        sourceLabel.maximumNumberOfLines = 1
        sourceLabel.isEditable = false
        sourceLabel.isSelectable = false
        sourceLabel.drawsBackground = false
        sourceLabel.isBezeled = false
        sourceLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        sourceLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        messageLabel.translatesAutoresizingMaskIntoConstraints = false
        messageLabel.font = LogStreamAssets.messageFont
        messageLabel.usesSingleLineMode = true
        messageLabel.lineBreakMode = .byTruncatingTail
        messageLabel.maximumNumberOfLines = 1
        messageLabel.isEditable = false
        messageLabel.isSelectable = false
        messageLabel.drawsBackground = false
        messageLabel.isBezeled = false
        messageLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        messageLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        copyButton.translatesAutoresizingMaskIntoConstraints = false
        copyButton.isBordered = false
        copyButton.bezelStyle = .regularSquare
        copyButton.imagePosition = .imageOnly
        copyButton.imageScaling = .scaleProportionallyDown
        copyButton.target = self
        copyButton.action = #selector(handleCopyButtonTap(_:))
        copyButton.refusesFirstResponder = true

        addSubview(highlightBackground)
        addSubview(topDivider)
        addSubview(timestampLabel)
        badgeContainer.addSubview(badgeLabel)
        addSubview(badgeContainer)
        addSubview(categoryLabel)
        addSubview(metaDotLabel)
        addSubview(sourceLabel)
        addSubview(messageLabel)
        addSubview(copyButton)

        NSLayoutConstraint.activate([
            topDivider.topAnchor.constraint(equalTo: topAnchor),
            topDivider.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            topDivider.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            topDivider.heightAnchor.constraint(equalToConstant: 1),

            highlightBackground.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            highlightBackground.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2),
            highlightBackground.leadingAnchor.constraint(equalTo: leadingAnchor),
            highlightBackground.trailingAnchor.constraint(equalTo: trailingAnchor),

            timestampLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            timestampLabel.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            timestampLabel.widthAnchor.constraint(equalToConstant: 82),

            badgeContainer.leadingAnchor.constraint(equalTo: timestampLabel.trailingAnchor, constant: 8),
            badgeContainer.topAnchor.constraint(equalTo: topAnchor, constant: 9),
            badgeContainer.widthAnchor.constraint(equalToConstant: 34),
            badgeContainer.heightAnchor.constraint(equalToConstant: 18),

            badgeLabel.centerXAnchor.constraint(equalTo: badgeContainer.centerXAnchor),
            badgeLabel.centerYAnchor.constraint(equalTo: badgeContainer.centerYAnchor),

            copyButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            copyButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            copyButton.widthAnchor.constraint(equalToConstant: 26),
            copyButton.heightAnchor.constraint(equalToConstant: 26),

            categoryLabel.leadingAnchor.constraint(equalTo: badgeContainer.trailingAnchor, constant: 8),
            categoryLabel.topAnchor.constraint(equalTo: topAnchor, constant: 8),

            metaDotLabel.leadingAnchor.constraint(equalTo: categoryLabel.trailingAnchor, constant: 6),
            metaDotLabel.firstBaselineAnchor.constraint(equalTo: categoryLabel.firstBaselineAnchor),

            sourceLabel.leadingAnchor.constraint(equalTo: metaDotLabel.trailingAnchor, constant: 6),
            sourceLabel.firstBaselineAnchor.constraint(equalTo: categoryLabel.firstBaselineAnchor),
            sourceLabel.trailingAnchor.constraint(lessThanOrEqualTo: copyButton.leadingAnchor, constant: -6),

            messageLabel.leadingAnchor.constraint(equalTo: badgeContainer.trailingAnchor, constant: 8),
            messageLabel.trailingAnchor.constraint(equalTo: copyButton.leadingAnchor, constant: -6),
            messageLabel.topAnchor.constraint(equalTo: categoryLabel.bottomAnchor, constant: 4)
        ])
    }

    @objc
    private func handleCopyButtonTap(_ sender: Any?) {
        onCopyTap?(currentEntryID)
    }

    func configure(
        entry: AppLogEntry,
        formattedTime: String,
        categoryLabel categoryText: String,
        copyTooltip: String,
        showTopDivider: Bool,
        theme: HimalayaTheme,
        isWindowActive: Bool,
        isCopied: Bool,
        isHovered: Bool,
        isSelected: Bool,
        onCopyTap: @escaping @MainActor (UInt64) -> Void
    ) {
        self.currentEntryID = entry.id
        self.onCopyTap = onCopyTap

        let palette = LogStreamPalette.resolve(theme: theme)

        topDivider.isHidden = !showTopDivider
        topDivider.layer?.backgroundColor = palette.borderSubtleCG

        timestampLabel.stringValue = formattedTime
        timestampLabel.textColor = palette.textTertiary

        let badgeColors = palette.badgeColors(for: entry.level)
        badgeLabel.stringValue = entry.level.shortCode
        badgeLabel.textColor = badgeColors.foreground
        badgeContainer.layer?.backgroundColor = badgeColors.backgroundCG

        categoryLabel.stringValue = categoryText
        categoryLabel.textColor = palette.textSecondary

        metaDotLabel.textColor = palette.textTertiary

        sourceLabel.stringValue = entry.source
        sourceLabel.textColor = palette.textTertiary

        messageLabel.stringValue = entry.message
        messageLabel.textColor = palette.textPrimary

        if copyButton.toolTip != copyTooltip {
            copyButton.toolTip = copyTooltip
        }
        copyButton.setAccessibilityLabel(copyTooltip)

        applyInteractiveState(
            theme: theme,
            isWindowActive: isWindowActive,
            isCopied: isCopied,
            isHovered: isHovered,
            isSelected: isSelected
        )
    }

    func setShowTopDivider(_ show: Bool) {
        topDivider.isHidden = !show
    }

    func applyInteractiveState(
        theme: HimalayaTheme,
        isWindowActive: Bool,
        isCopied: Bool,
        isHovered: Bool,
        isSelected: Bool
    ) {
        let palette = LogStreamPalette.resolve(theme: theme)

        if isSelected {
            highlightBackground.layer?.backgroundColor = isWindowActive
                ? palette.selectedAccentCG
                : palette.selectedNeutralCG
        } else if isHovered {
            highlightBackground.layer?.backgroundColor = palette.hoverNeutralCG
        } else {
            highlightBackground.layer?.backgroundColor = palette.clearCG
        }

        if isCopied {
            copyButton.image = LogStreamAssets.checkmarkImage
            copyButton.contentTintColor = palette.statusGreen
            copyButton.alphaValue = 1.0
        } else {
            copyButton.image = LogStreamAssets.copyImage
            copyButton.contentTintColor = palette.textTertiary
            copyButton.alphaValue = (isHovered || isSelected) ? 0.9 : 0.25
        }
    }
}

// MARK: - Cached Identifiers, Fonts, Symbols & Dynamic Design-Token Palette

private extension NSUserInterfaceItemIdentifier {
    static let logEntryColumn = NSUserInterfaceItemIdentifier("HimalayaLogEntryColumn")
    static let logEntryCell = NSUserInterfaceItemIdentifier("HimalayaLogEntryCell")
}

@MainActor
private enum LogStreamAssets {
    static let timestampFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
    static let badgeFont = NSFont.monospacedSystemFont(ofSize: 10, weight: .bold)
    static let categoryFont = NSFont.systemFont(ofSize: 11, weight: .semibold)
    static let sourceFont = NSFont.monospacedSystemFont(ofSize: 11, weight: .medium)
    static let messageFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)

    static let copyImage: NSImage? = {
        let config = NSImage.SymbolConfiguration(pointSize: 11, weight: .medium)
        let image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
        image?.isTemplate = true
        return image
    }()

    static let checkmarkImage: NSImage? = {
        let config = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
        let image = NSImage(systemSymbolName: "checkmark", accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
        image?.isTemplate = true
        return image
    }()
}

/// 100% dynamic palette derived directly from `HimalayaTheme` and `HimalayaColor` (zero hardcoded sRGB literals).
@MainActor
private struct LogStreamPalette {
    let textPrimary: NSColor
    let textSecondary: NSColor
    let textTertiary: NSColor
    let statusGreen: NSColor
    let borderSubtleCG: CGColor
    let hoverNeutralCG: CGColor
    let selectedNeutralCG: CGColor
    let selectedAccentCG: CGColor
    let clearCG: CGColor

    let debugBadge: (foreground: NSColor, backgroundCG: CGColor)
    let infoBadge: (foreground: NSColor, backgroundCG: CGColor)
    let warningBadge: (foreground: NSColor, backgroundCG: CGColor)
    let errorBadge: (foreground: NSColor, backgroundCG: CGColor)

    static func resolve(theme: HimalayaTheme) -> LogStreamPalette {
        let isDark = theme.isDark
        let textPrimary = NSColor(HimalayaColor.textPrimary(isDark))
        let textSecondary = NSColor(HimalayaColor.textSecondary(isDark))
        let textTertiary = NSColor(HimalayaColor.textTertiary(isDark))
        let statusGreen = NSColor(HimalayaColor.statusGreen(isDark))
        let statusAmber = NSColor(HimalayaColor.statusAmber(isDark))
        let statusRed = NSColor(HimalayaColor.statusRed(isDark))
        let accentNS = NSColor(theme.accent)
        let infoTint = NSColor(HimalayaTheme.accentColor(for: .glacier, isDark: isDark))

        let borderSubtleCG = NSColor(HimalayaColor.borderSubtle(isDark)).cgColor
        let hoverNeutralCG = NSColor(HimalayaColor.hoverNeutral(isDark)).cgColor
        let selectedNeutralCG = NSColor(HimalayaColor.selectedNeutral(isDark)).cgColor
        let selectedAccentCG = accentNS.withAlphaComponent(isDark ? 0.18 : 0.11).cgColor
        let debugTrackCG = NSColor(HimalayaColor.segmentedTrack(isDark)).cgColor

        return LogStreamPalette(
            textPrimary: textPrimary,
            textSecondary: textSecondary,
            textTertiary: textTertiary,
            statusGreen: statusGreen,
            borderSubtleCG: borderSubtleCG,
            hoverNeutralCG: hoverNeutralCG,
            selectedNeutralCG: selectedNeutralCG,
            selectedAccentCG: selectedAccentCG,
            clearCG: NSColor.clear.cgColor,
            debugBadge: (textTertiary, debugTrackCG),
            infoBadge: (infoTint, infoTint.withAlphaComponent(isDark ? 0.18 : 0.11).cgColor),
            warningBadge: (statusAmber, statusAmber.withAlphaComponent(isDark ? 0.20 : 0.13).cgColor),
            errorBadge: (statusRed, statusRed.withAlphaComponent(isDark ? 0.22 : 0.13).cgColor)
        )
    }

    func badgeColors(for level: AppLogLevel) -> (foreground: NSColor, backgroundCG: CGColor) {
        switch level {
        case .debug: return debugBadge
        case .info: return infoBadge
        case .warning: return warningBadge
        case .error: return errorBadge
        }
    }
}

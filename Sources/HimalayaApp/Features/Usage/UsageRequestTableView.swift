import AppKit
import Foundation
import HimalayaCore
import HimalayaDesign
import QuartzCore
import SwiftUI

/// Shared pixel-aligned column geometry between the SwiftUI sortable header and AppKit `UsageRequestCellView`.
enum UsageRequestTableColumns {
    static let compactThreshold: CGFloat = 480
    static let fixedRowHeight: CGFloat = 52
    static let rowHorizontalPadding: CGFloat = 6
    static let spacing: CGFloat = 6
    static let speedWidth: CGFloat = 90
    static let compactSpeedWidth: CGFloat = 78
    static let cacheWidth: CGFloat = 66
    static let tokensWidth: CGFloat = 116
    static let compactTokensWidth: CGFloat = 74
    static let costWidth: CGFloat = 72
    static let compactCostWidth: CGFloat = 64
    static let cacheBarWidth: CGFloat = 48
    static let cacheBarHeight: CGFloat = 3
}

/// Native AppKit `NSScrollView` + `NSTableView` virtualized per-request telemetry table (Option A).
///
/// Performance & Design Contracts:
/// - Fixed `52pt` row height (`usesAutomaticRowHeights = false`) with pure AppKit cell reuse (zero SwiftUI hosting cells).
/// - On-demand zero-ICU formatting only for visible viewport rows (~12–20 cells mounted even for 100k+ requests).
/// - 100% dynamic `HimalayaTheme`/`HimalayaColor` palette with instant light/dark & 4-accent sync.
/// - Enforces `.overlay` scrollers via `HimalayaOverlayScroller` (`allOverlayScrollersOK`).
/// - Click opens Request Detail Sheet (NEVER silently mutates system clipboard); `↑/↓` selects, `Return` inspects, `⌘C` copies.
struct UsageRequestTableView: NSViewRepresentable {
    let requests: [UsageRequestRecord]
    let dataRevision: UInt64
    let scrollToTopToken: UInt64
    let selectedKey: TurnKey?
    let referenceDate: Date
    let theme: HimalayaTheme
    let isWindowActive: Bool
    let l10n: L10n
    let onSelectRequest: @MainActor (TurnKey?) -> Void
    let onInspectRequest: @MainActor (TurnKey) -> Void
    let onCopySummary: @MainActor (UsageRequestRecord) -> Void
    let onFilterModel: @MainActor (String) -> Void
    let fastRowIndexLookup: (@MainActor (TurnKey) -> Int?)?

    func makeCoordinator() -> Coordinator {
        Coordinator(
            requests: requests,
            dataRevision: dataRevision,
            scrollToTopToken: scrollToTopToken,
            selectedKey: selectedKey,
            referenceDate: referenceDate,
            theme: theme,
            isWindowActive: isWindowActive,
            l10n: l10n,
            onSelectRequest: onSelectRequest,
            onInspectRequest: onInspectRequest,
            onCopySummary: onCopySummary,
            onFilterModel: onFilterModel,
            fastRowIndexLookup: fastRowIndexLookup
        )
    }

    func makeNSView(context: Context) -> UsageRequestScrollView {
        let scrollView = UsageRequestScrollView(frame: NSRect(x: 0, y: 0, width: 640, height: 320))
        scrollView.identifier = NSUserInterfaceItemIdentifier("usage.requests.scrollView")
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false
        scrollView.backgroundColor = .clear
        scrollView.contentView.drawsBackground = false
        scrollView.appearance = NSAppearance(named: theme.isDark ? .darkAqua : .aqua)
        HimalayaOverlayScroller.enforce(on: scrollView, hidden: false)

        let tableView = UsageRequestNSTableView(frame: scrollView.bounds)
        tableView.identifier = NSUserInterfaceItemIdentifier("usage.requests.tableView")
        tableView.style = .plain
        tableView.headerView = nil
        tableView.backgroundColor = .clear
        tableView.selectionHighlightStyle = .none
        tableView.intercellSpacing = .zero
        tableView.usesAutomaticRowHeights = false
        tableView.rowSizeStyle = .custom
        tableView.rowHeight = UsageRequestTableColumns.fixedRowHeight
        tableView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        tableView.allowsMultipleSelection = false
        tableView.allowsEmptySelection = true
        tableView.allowsColumnReordering = false
        tableView.allowsColumnResizing = false
        tableView.allowsColumnSelection = false
        tableView.usesAlternatingRowBackgroundColors = false
        tableView.gridStyleMask = []
        tableView.focusRingType = .none

        let column = NSTableColumn(identifier: .usageRequestColumn)
        column.resizingMask = .autoresizingMask
        column.isEditable = false
        column.minWidth = 240
        column.width = max(240, scrollView.contentSize.width)
        tableView.addTableColumn(column)

        let coordinator = context.coordinator
        tableView.dataSource = coordinator
        tableView.delegate = coordinator
        tableView.target = coordinator
        tableView.action = #selector(Coordinator.handleRowClick(_:))
        tableView.onInspectSelectedRow = { [weak coordinator] in
            coordinator?.inspectSelectedRow()
        }
        tableView.onCopySelectedRow = { [weak coordinator] in
            coordinator?.copySelectedRow()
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

    func updateNSView(_ scrollView: UsageRequestScrollView, context: Context) {
        context.coordinator.update(
            requests: requests,
            dataRevision: dataRevision,
            scrollToTopToken: scrollToTopToken,
            selectedKey: selectedKey,
            referenceDate: referenceDate,
            theme: theme,
            isWindowActive: isWindowActive,
            l10n: l10n,
            onSelectRequest: onSelectRequest,
            onInspectRequest: onInspectRequest,
            onCopySummary: onCopySummary,
            onFilterModel: onFilterModel,
            fastRowIndexLookup: fastRowIndexLookup,
            scrollView: scrollView
        )
    }

    // MARK: - Coordinator

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        private var requests: [UsageRequestRecord]
        private var lastDataRevision: UInt64
        private var lastScrollToTopToken: UInt64
        private var lastSelectedKey: TurnKey?
        private var referenceDate: Date
        private var referenceLocalYear: Int32
        private var referenceLocalYearDay: Int32
        private var lastTheme: HimalayaTheme
        private var lastIsWindowActive: Bool
        private var lastLanguage: ResolvedLanguage
        private var l10n: L10n
        private var palette: UsageRequestTablePalette

        private var onSelectRequest: @MainActor (TurnKey?) -> Void
        private var onInspectRequest: @MainActor (TurnKey) -> Void
        private var onCopySummary: @MainActor (UsageRequestRecord) -> Void
        private var onFilterModel: @MainActor (String) -> Void
        private var fastRowIndexLookup: (@MainActor (TurnKey) -> Int?)?

        private weak var scrollView: UsageRequestScrollView?
        private weak var tableView: UsageRequestNSTableView?
        private var lastSelectedRow: Int = -1
        private var isSyncingSelectionProgrammatically = false
        private var contextMenuRow: Int = -1

        init(
            requests: [UsageRequestRecord],
            dataRevision: UInt64,
            scrollToTopToken: UInt64,
            selectedKey: TurnKey?,
            referenceDate: Date,
            theme: HimalayaTheme,
            isWindowActive: Bool,
            l10n: L10n,
            onSelectRequest: @escaping @MainActor (TurnKey?) -> Void,
            onInspectRequest: @escaping @MainActor (TurnKey) -> Void,
            onCopySummary: @escaping @MainActor (UsageRequestRecord) -> Void,
            onFilterModel: @escaping @MainActor (String) -> Void,
            fastRowIndexLookup: (@MainActor (TurnKey) -> Int?)?
        ) {
            self.requests = requests
            self.lastDataRevision = dataRevision
            self.lastScrollToTopToken = scrollToTopToken
            self.lastSelectedKey = selectedKey
            self.referenceDate = referenceDate
            let localRef = UsageViewModel.localYearAndDay(for: referenceDate)
            self.referenceLocalYear = localRef.year
            self.referenceLocalYearDay = localRef.yearDay
            self.lastTheme = theme
            self.lastIsWindowActive = isWindowActive
            self.lastLanguage = l10n.lang
            self.l10n = l10n
            self.palette = UsageRequestTablePalette.resolve(theme: theme)
            self.onSelectRequest = onSelectRequest
            self.onInspectRequest = onInspectRequest
            self.onCopySummary = onCopySummary
            self.onFilterModel = onFilterModel
            self.fastRowIndexLookup = fastRowIndexLookup
        }

        fileprivate func attach(scrollView: UsageRequestScrollView, tableView: UsageRequestNSTableView) {
            self.scrollView = scrollView
            self.tableView = tableView
        }

        func syncInitialSelection() {
            guard let key = lastSelectedKey, let tableView else { return }
            if let idx = findRowIndex(for: key) {
                applyProgrammaticSelection(row: idx, tableView: tableView)
            }
        }

        func update(
            requests: [UsageRequestRecord],
            dataRevision: UInt64,
            scrollToTopToken: UInt64,
            selectedKey: TurnKey?,
            referenceDate: Date,
            theme: HimalayaTheme,
            isWindowActive: Bool,
            l10n: L10n,
            onSelectRequest: @escaping @MainActor (TurnKey?) -> Void,
            onInspectRequest: @escaping @MainActor (TurnKey) -> Void,
            onCopySummary: @escaping @MainActor (UsageRequestRecord) -> Void,
            onFilterModel: @escaping @MainActor (String) -> Void,
            fastRowIndexLookup: (@MainActor (TurnKey) -> Int?)?,
            scrollView: UsageRequestScrollView
        ) {
            self.onSelectRequest = onSelectRequest
            self.onInspectRequest = onInspectRequest
            self.onCopySummary = onCopySummary
            self.onFilterModel = onFilterModel
            self.fastRowIndexLookup = fastRowIndexLookup
            self.l10n = l10n
            if abs(referenceDate.timeIntervalSince(self.referenceDate)) >= 1.0 {
                self.referenceDate = referenceDate
                let localRef = UsageViewModel.localYearAndDay(for: referenceDate)
                self.referenceLocalYear = localRef.year
                self.referenceLocalYearDay = localRef.yearDay
            }

            let dataChanged = dataRevision != lastDataRevision
            let scrollResetRequested = scrollToTopToken != lastScrollToTopToken
            let themeChanged = theme != lastTheme
            let activeChanged = isWindowActive != lastIsWindowActive
            let languageChanged = l10n.lang != lastLanguage
            let selectionChanged = selectedKey != lastSelectedKey

            self.lastDataRevision = dataRevision
            self.lastScrollToTopToken = scrollToTopToken
            self.lastSelectedKey = selectedKey
            self.lastTheme = theme
            self.lastIsWindowActive = isWindowActive
            self.lastLanguage = l10n.lang

            if themeChanged {
                self.palette = UsageRequestTablePalette.resolve(theme: theme)
                scrollView.appearance = NSAppearance(named: theme.isDark ? .darkAqua : .aqua)
            }
            HimalayaOverlayScroller.enforce(on: scrollView, hidden: false)

            guard let tableView else { return }

            if dataChanged {
                let previousRequests = self.requests
                self.requests = requests
                if previousRequests.count >= 1_000 {
                    Task.detached(priority: .utility) {
                        _ = previousRequests
                    }
                }
                tableView.resetHoveredRow()
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                tableView.reloadData()
                CATransaction.commit()
                if let key = selectedKey, let idx = findRowIndex(for: key) {
                    applyProgrammaticSelection(row: idx, tableView: tableView)
                } else {
                    applyProgrammaticSelection(row: -1, tableView: tableView)
                }
            } else if themeChanged || activeChanged || languageChanged {
                refreshVisibleCells(in: tableView)
            } else if selectionChanged {
                if let key = selectedKey, let idx = findRowIndex(for: key) {
                    applyProgrammaticSelection(row: idx, tableView: tableView)
                } else {
                    applyProgrammaticSelection(row: -1, tableView: tableView)
                }
            }

            if scrollResetRequested {
                scrollView.contentView.scroll(to: .zero)
                scrollView.reflectScrolledClipView(scrollView.contentView)
            }
            scrollView.syncColumnWidthIfNeeded()
        }

        // MARK: NSTableViewDataSource

        func numberOfRows(in tableView: NSTableView) -> Int {
            requests.count
        }

        // MARK: NSTableViewDelegate

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard row >= 0, row < requests.count else { return nil }
            let cell: UsageRequestCellView
            if let reused = tableView.makeView(withIdentifier: .usageRequestRowCell, owner: self) as? UsageRequestCellView {
                cell = reused
            } else {
                cell = UsageRequestCellView()
                cell.identifier = .usageRequestRowCell
            }
            configure(cell: cell, at: row, in: tableView)
            return cell
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !isSyncingSelectionProgrammatically, let tableView else { return }
            let prevRow = lastSelectedRow
            let newRow = tableView.selectedRow
            lastSelectedRow = newRow

            if prevRow >= 0, prevRow < requests.count {
                refreshRowStyle(prevRow, in: tableView)
            }
            if newRow >= 0, newRow < requests.count {
                refreshRowStyle(newRow, in: tableView)
                let key = requests[newRow].turnKey
                lastSelectedKey = key
                onSelectRequest(key)
            } else {
                lastSelectedKey = nil
                onSelectRequest(nil)
            }
        }

        // MARK: Actions

        @objc
        func handleRowClick(_ sender: Any?) {
            guard let tableView else { return }
            let clickedRow = tableView.clickedRow
            guard clickedRow >= 0, clickedRow < requests.count else { return }
            let record = requests[clickedRow]
            lastSelectedKey = record.turnKey
            onInspectRequest(record.turnKey)
        }

        func inspectSelectedRow() {
            guard let tableView else { return }
            let row = tableView.selectedRow
            guard row >= 0, row < requests.count else { return }
            onInspectRequest(requests[row].turnKey)
        }

        func copySelectedRow() {
            guard let tableView else { return }
            let row = tableView.selectedRow
            guard row >= 0, row < requests.count else { return }
            onCopySummary(requests[row])
        }

        func handleHoverRowChanged(from oldRow: Int, to newRow: Int) {
            guard let tableView else { return }
            if oldRow >= 0, oldRow < requests.count {
                refreshRowStyle(oldRow, in: tableView)
            }
            if newRow >= 0, newRow < requests.count {
                refreshRowStyle(newRow, in: tableView)
            }
        }

        func makeContextMenu(forRow row: Int) -> NSMenu? {
            guard row >= 0, row < requests.count else { return nil }
            contextMenuRow = row
            let menu = NSMenu(title: "")

            let inspectItem = NSMenuItem(
                title: l10n.usageContextInspectDetail,
                action: #selector(contextInspectRow),
                keyEquivalent: ""
            )
            inspectItem.target = self
            menu.addItem(inspectItem)

            let copyItem = NSMenuItem(
                title: l10n.usageContextCopySummary,
                action: #selector(contextCopyRowSummary),
                keyEquivalent: ""
            )
            copyItem.target = self
            menu.addItem(copyItem)

            menu.addItem(.separator())

            let filterItem = NSMenuItem(
                title: l10n.usageContextFilterModel,
                action: #selector(contextFilterRowModel),
                keyEquivalent: ""
            )
            filterItem.target = self
            menu.addItem(filterItem)
            return menu
        }

        @objc
        private func contextInspectRow() {
            guard contextMenuRow >= 0, contextMenuRow < requests.count else { return }
            onInspectRequest(requests[contextMenuRow].turnKey)
        }

        @objc
        private func contextCopyRowSummary() {
            guard contextMenuRow >= 0, contextMenuRow < requests.count else { return }
            onCopySummary(requests[contextMenuRow])
        }

        @objc
        private func contextFilterRowModel() {
            guard contextMenuRow >= 0, contextMenuRow < requests.count else { return }
            onFilterModel(requests[contextMenuRow].canonicalFamilyID)
        }

        // MARK: Helpers

        private func findRowIndex(for key: TurnKey) -> Int? {
            if lastSelectedRow >= 0,
               lastSelectedRow < requests.count,
               requests[lastSelectedRow].turnKey == key {
                return lastSelectedRow
            }
            if let fastIdx = fastRowIndexLookup?(key),
               fastIdx >= 0,
               fastIdx < requests.count,
               requests[fastIdx].turnKey == key {
                return fastIdx
            }
            return requests.firstIndex(where: { $0.turnKey == key })
        }

        private func applyProgrammaticSelection(row: Int, tableView: UsageRequestNSTableView) {
            let prev = lastSelectedRow
            if row < 0 && prev < 0 && tableView.selectedRow < 0 {
                return
            }
            isSyncingSelectionProgrammatically = true
            if row >= 0, row < requests.count {
                tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                lastSelectedRow = row
            } else {
                tableView.deselectAll(nil)
                lastSelectedRow = -1
            }
            isSyncingSelectionProgrammatically = false
            if prev >= 0, prev < requests.count {
                refreshRowStyle(prev, in: tableView)
            }
            if row >= 0, row < requests.count {
                refreshRowStyle(row, in: tableView)
            }
        }

        private func refreshVisibleCells(in tableView: UsageRequestNSTableView) {
            let visibleRange = tableView.rows(in: tableView.visibleRect)
            guard visibleRange.length > 0 else { return }
            let upper = min(requests.count, visibleRange.location + visibleRange.length)
            for row in visibleRange.location..<upper {
                if let cell = tableView.view(atColumn: 0, row: row, makeIfNecessary: false) as? UsageRequestCellView {
                    configure(cell: cell, at: row, in: tableView)
                }
            }
        }

        private func refreshRowStyle(_ row: Int, in tableView: UsageRequestNSTableView) {
            guard let cell = tableView.view(atColumn: 0, row: row, makeIfNecessary: false) as? UsageRequestCellView else {
                return
            }
            let isSelected = (tableView.selectedRow == row)
            let isHovered = (tableView.hoveredRow == row)
            cell.updateHighlight(
                isSelected: isSelected,
                isHovered: isHovered,
                isWindowActive: lastIsWindowActive,
                palette: palette
            )
        }

        private func configure(cell: UsageRequestCellView, at row: Int, in tableView: NSTableView) {
            let record = requests[row]
            let isSelected = (tableView.selectedRow == row)
            let isHovered = ((tableView as? UsageRequestNSTableView)?.hoveredRow == row)
            cell.configure(
                record: record,
                showTopDivider: row > 0,
                referenceLocalYear: referenceLocalYear,
                referenceLocalYearDay: referenceLocalYearDay,
                l10n: l10n,
                palette: palette,
                isSelected: isSelected,
                isHovered: isHovered,
                isWindowActive: lastIsWindowActive
            )
        }
    }
}

// MARK: - AppKit Scroll & Table Subclasses

@MainActor
final class UsageRequestScrollView: NSScrollView {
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
            var frame = tableView.frame
            frame.size.width = targetWidth
            tableView.frame = frame
        }
    }
}

@MainActor
private final class UsageRequestNSTableView: NSTableView {
    var onInspectSelectedRow: (@MainActor () -> Void)?
    var onCopySelectedRow: (@MainActor () -> Void)?
    var onHoverRowChanged: (@MainActor (Int, Int) -> Void)?
    var contextMenuProvider: (@MainActor (Int) -> NSMenu?)?

    private(set) var hoveredRow: Int = -1
    private var hoverTrackingArea: NSTrackingArea?

    override var acceptsFirstResponder: Bool { true }

    func resetHoveredRow() {
        hoveredRow = -1
    }

    private func updateHoveredRow(to newRow: Int) {
        guard newRow != hoveredRow else { return }
        let old = hoveredRow
        hoveredRow = newRow
        onHoverRowChanged?(old, newRow)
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

    override func keyDown(with event: NSEvent) {
        guard HimalayaKeyboardSafety.canHandleCustomKeyEvent() else {
            super.keyDown(with: event)
            return
        }
        // Return / Enter opens Detail Sheet for keyboard-selected row.
        if event.keyCode == 36 || event.keyCode == 76 {
            if selectedRow >= 0 && selectedRow < numberOfRows {
                onInspectSelectedRow?()
                return
            }
        }
        super.keyDown(with: event)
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
}

// MARK: - Pure AppKit Reusable Cell (Fixed 52pt Two-Line Homogeneity)

@MainActor
private final class UsageRequestCellView: NSTableCellView {
    private let highlightLayer = CALayer()
    private let topDividerLayer = CALayer()
    private let cacheTrackLayer = CALayer()
    private let cacheFillLayer = CALayer()

    private let modelLabel = UsageRequestCellView.makeLabel(font: UsageRequestAssets.modelFont, alignment: .left)
    private let timeLabel = UsageRequestCellView.makeLabel(font: UsageRequestAssets.subtitleMonoFont, alignment: .left)

    private let speedLabel = UsageRequestCellView.makeLabel(font: UsageRequestAssets.metricSemiboldFont, alignment: .right)
    private let ttftLabel = UsageRequestCellView.makeLabel(font: UsageRequestAssets.microFont, alignment: .right)

    private let cacheLabel = UsageRequestCellView.makeLabel(font: UsageRequestAssets.metricSemiboldFont, alignment: .right)

    private let tokensLabel = UsageRequestCellView.makeLabel(font: UsageRequestAssets.metricMediumFont, alignment: .right)
    private let tokensBreakdownLabel = UsageRequestCellView.makeLabel(font: UsageRequestAssets.microFont, alignment: .right)

    private let costLabel = UsageRequestCellView.makeLabel(font: UsageRequestAssets.costFont, alignment: .right)
    private let costSubLabel = UsageRequestCellView.makeLabel(font: UsageRequestAssets.microFont, alignment: .right)

    private var cacheFillFraction: CGFloat? = nil
    private var showTopDivider: Bool = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false

        highlightLayer.cornerRadius = HimalayaRadius.cardInner
        layer?.addSublayer(highlightLayer)
        layer?.addSublayer(topDividerLayer)

        cacheTrackLayer.cornerRadius = UsageRequestTableColumns.cacheBarHeight / 2.0
        cacheFillLayer.cornerRadius = UsageRequestTableColumns.cacheBarHeight / 2.0
        layer?.addSublayer(cacheTrackLayer)
        layer?.addSublayer(cacheFillLayer)

        for label in [
            modelLabel, timeLabel,
            speedLabel, ttftLabel,
            cacheLabel,
            tokensLabel, tokensBreakdownLabel,
            costLabel, costSubLabel
        ] {
            addSubview(label)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isFlipped: Bool { true }

    func configure(
        record: UsageRequestRecord,
        showTopDivider: Bool,
        referenceLocalYear: Int32,
        referenceLocalYearDay: Int32,
        l10n: L10n,
        palette: UsageRequestTablePalette,
        isSelected: Bool,
        isHovered: Bool,
        isWindowActive: Bool
    ) {
        self.showTopDivider = showTopDivider

        // Column 1: Model display name + Time & Step index
        Self.setText(modelLabel, record.displayName)
        modelLabel.textColor = palette.textPrimary

        let timeText = UsageViewModel.formatLocalRequestRowTime(
            record.timestamp,
            referenceYear: referenceLocalYear,
            referenceYearDay: referenceLocalYearDay
        )
        Self.setText(timeLabel, "\(timeText) · #\(record.turnKey.stepIndex)")
        timeLabel.textColor = palette.textTertiary

        // Column 2: Decode tok/s + TTFT / honest exclusion reason
        let hasSpeed = record.decodeTokensPerSecond != nil
        Self.setText(speedLabel, UsageViewModel.formatSpeedWithUnit(record.decodeTokensPerSecond))
        speedLabel.textColor = hasSpeed ? palette.textPrimary : palette.textTertiary

        let nextTTFT: String
        if hasSpeed {
            if let ttft = record.ttftMs {
                nextTTFT = "TTFT \(UsageViewModel.formatLatencyMs(Double(ttft)))"
            } else if let stream = record.streamingMs {
                nextTTFT = UsageViewModel.formatLatencyMs(Double(stream))
            } else {
                nextTTFT = "—"
            }
        } else if let reason = record.speedExclusionReason {
            nextTTFT = l10n.usageSpeedExclusionShort(reason)
        } else {
            nextTTFT = "—"
        }
        Self.setText(ttftLabel, nextTTFT)
        ttftLabel.textColor = palette.textTertiary

        // Column 3: Cache hit rate + micro-bar
        let cacheTone = UsageCacheTone.classify(record.cacheHitRate)
        let cacheColor = palette.cacheColor(for: cacheTone)
        Self.setText(cacheLabel, UsageViewModel.formatCacheHitRate(record.cacheHitRate))
        cacheLabel.textColor = cacheColor
        cacheFillFraction = record.cacheHitRate.map { CGFloat(min(max($0, 0.0), 1.0)) }
        cacheTrackLayer.backgroundColor = palette.segmentedTrackCG
        cacheTrackLayer.opacity = (cacheFillFraction == nil) ? 0.45 : 1.0
        cacheFillLayer.backgroundColor = cacheColor.cgColor

        // Column 4: Total tokens + In / Out / Cache Read breakdown
        Self.setText(tokensLabel, UsageViewModel.formatCompactTokens(record.totalTokens))
        tokensLabel.textColor = palette.textPrimary

        let inCompact = UsageViewModel.formatCompactTokens(record.inputTokens)
        let outCompact = UsageViewModel.formatCompactTokens(record.outputTokens)
        let cacheRCompact = UsageViewModel.formatCompactTokens(record.cacheReadTokens)
        Self.setText(tokensBreakdownLabel, "\(inCompact) / \(outCompact) / \(cacheRCompact)")
        tokensBreakdownLabel.textColor = palette.textTertiary

        // Column 5: Cost + Long-context tier or Total Duration / JSONL badge
        if record.isPriced {
            Self.setText(costLabel, UsageViewModel.formatCostUSD(record.totalCostUSD))
            costLabel.textColor = palette.textPrimary
        } else {
            Self.setText(costLabel, l10n.usageUnpricedShort)
            costLabel.textColor = palette.statusAmber
        }

        if record.costBreakdown.usedAboveThresholdRates {
            Self.setText(costSubLabel, l10n.usageLongContextShort)
            costSubLabel.textColor = palette.statusAmber
        } else if record.source == .transcriptJSONL {
            Self.setText(costSubLabel, "JSONL")
            costSubLabel.textColor = palette.textTertiary
        } else if let totalMs = record.totalDurationMs {
            Self.setText(costSubLabel, l10n.usageTotalDurationShort(UsageViewModel.formatLatencyMs(Double(totalMs))))
            costSubLabel.textColor = palette.textTertiary
        } else {
            Self.setText(costSubLabel, "")
            costSubLabel.textColor = palette.textTertiary
        }

        topDividerLayer.backgroundColor = palette.borderSubtleCG
        topDividerLayer.isHidden = !showTopDivider

        updateHighlight(
            isSelected: isSelected,
            isHovered: isHovered,
            isWindowActive: isWindowActive,
            palette: palette
        )
        needsLayout = true
    }

    @inline(__always)
    private static func setText(_ label: NSTextField, _ value: String) {
        if label.stringValue != value {
            label.stringValue = value
        }
    }

    func updateHighlight(
        isSelected: Bool,
        isHovered: Bool,
        isWindowActive: Bool,
        palette: UsageRequestTablePalette
    ) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if isSelected {
            highlightLayer.backgroundColor = isWindowActive ? palette.selectedAccentCG : palette.selectedNeutralCG
        } else if isHovered {
            highlightLayer.backgroundColor = palette.hoverNeutralCG
        } else {
            highlightLayer.backgroundColor = palette.clearCG
        }
        CATransaction.commit()
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        guard w > 1, h > 1 else { return }

        let compact = w < UsageRequestTableColumns.compactThreshold
        let padX = UsageRequestTableColumns.rowHorizontalPadding
        let gap = UsageRequestTableColumns.spacing

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        let hairline = 1.0 / (window?.backingScaleFactor ?? 2.0)
        topDividerLayer.frame = CGRect(x: padX, y: 0, width: max(0, w - padX * 2), height: hairline)
        highlightLayer.frame = CGRect(x: 0, y: 2, width: w, height: max(0, h - 4))

        let costW = compact ? UsageRequestTableColumns.compactCostWidth : UsageRequestTableColumns.costWidth
        let tokensW = compact ? UsageRequestTableColumns.compactTokensWidth : UsageRequestTableColumns.tokensWidth
        let cacheW = compact ? 0 : UsageRequestTableColumns.cacheWidth
        let speedW = compact ? UsageRequestTableColumns.compactSpeedWidth : UsageRequestTableColumns.speedWidth

        var cursorX = w - padX

        // Column 5: Cost (right-aligned)
        cursorX -= costW
        let costX = cursorX
        cursorX -= gap

        // Column 4: Tokens
        cursorX -= tokensW
        let tokensX = cursorX
        cursorX -= gap

        // Column 3: Cache (hidden in compact width)
        var cacheX: CGFloat = 0
        if !compact {
            cursorX -= cacheW
            cacheX = cursorX
            cursorX -= gap
        }

        // Column 2: Speed (tok/s)
        cursorX -= speedW
        let speedX = cursorX
        cursorX -= gap

        // Column 1: Model + Time (remaining width)
        let modelX = padX
        let modelW = max(80, cursorX - modelX)

        // Two-line vertical coordinates (52pt height, balanced optical baseline)
        let topY: CGFloat = 9
        let topH: CGFloat = 17
        let subY: CGFloat = 29
        let subH: CGFloat = 14

        modelLabel.frame = NSRect(x: modelX, y: topY, width: modelW, height: topH)
        timeLabel.frame = NSRect(x: modelX, y: subY, width: modelW, height: subH)

        speedLabel.frame = NSRect(x: speedX, y: topY, width: speedW, height: topH)
        ttftLabel.frame = NSRect(x: speedX, y: subY, width: speedW, height: subH)

        cacheLabel.isHidden = compact
        cacheTrackLayer.isHidden = compact
        cacheFillLayer.isHidden = compact || (cacheFillFraction == nil)
        if !compact {
            cacheLabel.frame = NSRect(x: cacheX, y: topY, width: cacheW, height: topH)
            let barX = cacheX + cacheW - UsageRequestTableColumns.cacheBarWidth
            let barY = subY + 5
            cacheTrackLayer.frame = CGRect(
                x: barX,
                y: barY,
                width: UsageRequestTableColumns.cacheBarWidth,
                height: UsageRequestTableColumns.cacheBarHeight
            )
            if let fraction = cacheFillFraction {
                let fillW = max(2, UsageRequestTableColumns.cacheBarWidth * fraction)
                cacheFillLayer.frame = CGRect(
                    x: barX,
                    y: barY,
                    width: fillW,
                    height: UsageRequestTableColumns.cacheBarHeight
                )
            }
        }

        tokensBreakdownLabel.isHidden = compact
        if compact {
            tokensLabel.frame = NSRect(x: tokensX, y: (h - topH) / 2.0, width: tokensW, height: topH)
        } else {
            tokensLabel.frame = NSRect(x: tokensX, y: topY, width: tokensW, height: topH)
            tokensBreakdownLabel.frame = NSRect(x: tokensX, y: subY, width: tokensW, height: subH)
        }

        if costSubLabel.stringValue.isEmpty {
            costLabel.frame = NSRect(x: costX, y: (h - topH) / 2.0, width: costW, height: topH)
            costSubLabel.isHidden = true
        } else {
            costSubLabel.isHidden = false
            costLabel.frame = NSRect(x: costX, y: topY, width: costW, height: topH)
            costSubLabel.frame = NSRect(x: costX, y: subY, width: costW, height: subH)
        }

        CATransaction.commit()
    }

    private static func makeLabel(font: NSFont, alignment: NSTextAlignment) -> NSTextField {
        let field = NSTextField(labelWithString: "")
        field.font = font
        field.alignment = alignment
        field.lineBreakMode = .byTruncatingTail
        field.maximumNumberOfLines = 1
        field.isBezeled = false
        field.drawsBackground = false
        field.isEditable = false
        field.isSelectable = false
        return field
    }
}

// MARK: - Identifiers, Fonts & Dynamic Theme Palette

private extension NSUserInterfaceItemIdentifier {
    static let usageRequestColumn = NSUserInterfaceItemIdentifier("HimalayaUsageRequestColumn")
    static let usageRequestRowCell = NSUserInterfaceItemIdentifier("HimalayaUsageRequestRowCell")
}

@MainActor
private enum UsageRequestAssets {
    static let modelFont = NSFont.systemFont(ofSize: 13, weight: .medium)
    static let subtitleMonoFont = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .medium)
    static let metricMediumFont = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
    static let metricSemiboldFont = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold)
    static let costFont = NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .semibold)
    static let microFont = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular)
}

@MainActor
private struct UsageRequestTablePalette {
    let textPrimary: NSColor
    let textTertiary: NSColor
    let statusGreen: NSColor
    let statusAmber: NSColor
    let statusRed: NSColor
    let borderSubtleCG: CGColor
    let segmentedTrackCG: CGColor
    let hoverNeutralCG: CGColor
    let selectedNeutralCG: CGColor
    let selectedAccentCG: CGColor
    let clearCG: CGColor

    static func resolve(theme: HimalayaTheme) -> UsageRequestTablePalette {
        let isDark = theme.isDark
        let accentNS = NSColor(theme.accent)
        return UsageRequestTablePalette(
            textPrimary: NSColor(HimalayaColor.textPrimary(isDark)),
            textTertiary: NSColor(HimalayaColor.textTertiary(isDark)),
            statusGreen: NSColor(HimalayaColor.statusGreen(isDark)),
            statusAmber: NSColor(HimalayaColor.statusAmber(isDark)),
            statusRed: NSColor(HimalayaColor.statusRed(isDark)),
            borderSubtleCG: NSColor(HimalayaColor.borderSubtle(isDark)).cgColor,
            segmentedTrackCG: NSColor(HimalayaColor.segmentedTrack(isDark)).cgColor,
            hoverNeutralCG: NSColor(HimalayaColor.hoverNeutral(isDark)).cgColor,
            selectedNeutralCG: NSColor(HimalayaColor.selectedNeutral(isDark)).cgColor,
            selectedAccentCG: accentNS.withAlphaComponent(isDark ? 0.18 : 0.11).cgColor,
            clearCG: NSColor.clear.cgColor
        )
    }

    func cacheColor(for tone: UsageCacheTone) -> NSColor {
        switch tone {
        case .warm: return statusGreen
        case .partial: return statusAmber
        case .cold: return statusRed
        case .unavailable: return textTertiary
        }
    }
}

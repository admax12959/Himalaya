import AppKit
import Foundation
import HimalayaCore
import HimalayaDesign
import QuartzCore
import SwiftUI

/// Shared pixel-aligned column geometry between `UsageRequestTableHeaderView` and `UsageRequestCellView`.
enum UsageRequestTableColumns {
    static let fixedRowHeight: CGFloat = 38
    static let headerHeight: CGFloat = 32
    static let rowHorizontalPadding: CGFloat = 10
    static let columnGap: CGFloat = 8

    static func minWidth(for column: UsageRequestColumnID) -> CGFloat {
        switch column {
        case .time: return 92
        case .model: return 172
        case .cost: return 74
        case .freshInput: return 72
        case .output: return 66
        case .cacheRead: return 72
        case .cacheWrite: return 72
        case .hitRate: return 58
        case .speed: return 84
        case .firstToken: return 60
        case .duration: return 64
        }
    }

    static func alignment(for column: UsageRequestColumnID) -> NSTextAlignment {
        switch column {
        case .time, .model:
            return .left
        default:
            return .right
        }
    }

    static func sortKey(for column: UsageRequestColumnID) -> UsageRequestSortKey? {
        switch column {
        case .time: return .timeDescending
        case .cost: return .costDescending
        case .hitRate: return .cacheHitRateDescending
        case .speed: return .estimatedSpeedDescending
        case .firstToken: return .ttftAscending
        case .duration: return .durationDescending
        default: return nil
        }
    }

    static func orderedVisibleColumns(from visible: Set<UsageRequestColumnID>) -> [UsageRequestColumnID] {
        UsageRequestColumnID.allCases.filter { !$0.isToggleable || visible.contains($0) }
    }

    static func minimumTotalWidth(for columns: [UsageRequestColumnID]) -> CGFloat {
        guard !columns.isEmpty else { return 320 }
        let widths = columns.reduce(CGFloat(0)) { $0 + minWidth(for: $1) }
        let gaps = CGFloat(max(0, columns.count - 1)) * columnGap
        return widths + gaps + rowHorizontalPadding * 2
    }

    /// Computes horizontal frames (`x`, `width`) for every visible column inside a row of `totalWidth`.
    /// Extra width above `minimumTotalWidth` expands the `.model` column cleanly so long tiered model IDs never clip.
    static func frames(
        for columns: [UsageRequestColumnID],
        in totalWidth: CGFloat
    ) -> [(column: UsageRequestColumnID, x: CGFloat, width: CGFloat)] {
        let minTotal = minimumTotalWidth(for: columns)
        let extra = max(0, totalWidth - minTotal)
        var cursorX = rowHorizontalPadding
        var out: [(UsageRequestColumnID, CGFloat, CGFloat)] = []
        out.reserveCapacity(columns.count)
        for col in columns {
            let baseW = minWidth(for: col)
            let w = (col == .model) ? (baseW + extra) : baseW
            out.append((col, cursorX, w))
            cursorX += w + columnGap
        }
        return out
    }
}

/// Native AppKit `NSScrollView` + `NSTableView` virtualized per-request telemetry table (CC Switch multi-column layout).
///
/// Performance & Design Contracts:
/// - Fixed `38pt` single-line row height (`usesAutomaticRowHeights = false`) with pure AppKit cell reuse (zero SwiftUI hosting cells).
/// - Sticky pure-AppKit sortable column header pinned vertically and synchronized horizontally with rows.
/// - On-demand zero-ICU formatting only for visible viewport rows (~15–20 cells mounted even for 100k+ requests).
/// - 100% dynamic `HimalayaTheme`/`HimalayaColor` palette with instant light/dark & 4-accent sync.
/// - Enforces `.overlay` scrollers via `HimalayaOverlayScroller` (`allOverlayScrollersOK`).
/// - Click opens Request Detail Sheet; `↑/↓` selects, `Return` inspects, `⌘C` copies.
struct UsageRequestTableView: NSViewRepresentable {
    let requests: [UsageRequestRecord]
    let dataRevision: UInt64
    let scrollToTopToken: UInt64
    let selectedKey: TurnKey?
    let visibleColumns: Set<UsageRequestColumnID>
    let activeSortKey: UsageRequestSortKey
    let referenceDate: Date
    let theme: HimalayaTheme
    let isWindowActive: Bool
    let l10n: L10n
    let onSelectSortKey: @MainActor (UsageRequestSortKey) -> Void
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
            visibleColumns: visibleColumns,
            activeSortKey: activeSortKey,
            referenceDate: referenceDate,
            theme: theme,
            isWindowActive: isWindowActive,
            l10n: l10n,
            onSelectSortKey: onSelectSortKey,
            onSelectRequest: onSelectRequest,
            onInspectRequest: onInspectRequest,
            onCopySummary: onCopySummary,
            onFilterModel: onFilterModel,
            fastRowIndexLookup: fastRowIndexLookup
        )
    }

    func makeNSView(context: Context) -> UsageRequestScrollView {
        let scrollView = UsageRequestScrollView(frame: NSRect(x: 0, y: 0, width: 760, height: 380))
        scrollView.identifier = NSUserInterfaceItemIdentifier("usage.requests.scrollView")
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false
        scrollView.backgroundColor = .clear
        scrollView.contentView.drawsBackground = false
        scrollView.appearance = NSAppearance(named: theme.isDark ? .darkAqua : .aqua)
        HimalayaOverlayScroller.enforce(on: scrollView, hidden: false)

        let orderedCols = UsageRequestTableColumns.orderedVisibleColumns(from: visibleColumns)
        let minTotalW = UsageRequestTableColumns.minimumTotalWidth(for: orderedCols)
        scrollView.minimumContentWidth = minTotalW

        let tableView = UsageRequestNSTableView(frame: scrollView.bounds)
        tableView.identifier = NSUserInterfaceItemIdentifier("usage.requests.tableView")
        tableView.style = .plain
        tableView.backgroundColor = .clear
        tableView.selectionHighlightStyle = .none
        tableView.intercellSpacing = .zero
        tableView.usesAutomaticRowHeights = false
        tableView.rowSizeStyle = .custom
        tableView.rowHeight = UsageRequestTableColumns.fixedRowHeight
        tableView.columnAutoresizingStyle = .noColumnAutoresizing
        tableView.allowsMultipleSelection = false
        tableView.allowsEmptySelection = true
        tableView.allowsColumnReordering = false
        tableView.allowsColumnResizing = false
        tableView.allowsColumnSelection = false
        tableView.usesAlternatingRowBackgroundColors = false
        tableView.gridStyleMask = []
        tableView.focusRingType = .none

        let headerView = UsageRequestTableHeaderView(
            frame: NSRect(x: 0, y: 0, width: max(minTotalW, scrollView.contentSize.width), height: UsageRequestTableColumns.headerHeight)
        )
        let coordinator = context.coordinator
        headerView.onSelectSortKey = { [weak coordinator] key in
            coordinator?.handleHeaderSortClick(key)
        }
        tableView.headerView = headerView

        let column = NSTableColumn(identifier: .usageRequestColumn)
        column.resizingMask = []
        column.isEditable = false
        column.minWidth = 320
        column.width = max(minTotalW, scrollView.contentSize.width)
        tableView.addTableColumn(column)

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
        coordinator.attach(scrollView: scrollView, tableView: tableView, headerView: headerView)
        headerView.configure(
            columns: orderedCols,
            activeSortKey: activeSortKey,
            l10n: l10n,
            palette: coordinator.currentPalette
        )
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
            visibleColumns: visibleColumns,
            activeSortKey: activeSortKey,
            referenceDate: referenceDate,
            theme: theme,
            isWindowActive: isWindowActive,
            l10n: l10n,
            onSelectSortKey: onSelectSortKey,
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
        private var orderedColumns: [UsageRequestColumnID]
        private var lastVisibleColumns: Set<UsageRequestColumnID>
        private var lastActiveSortKey: UsageRequestSortKey
        private var referenceDate: Date
        private var referenceLocalYear: Int32
        private var referenceLocalYearDay: Int32
        private var lastTheme: HimalayaTheme
        private var lastIsWindowActive: Bool
        private var lastLanguage: ResolvedLanguage
        private var l10n: L10n
        fileprivate private(set) var currentPalette: UsageRequestTablePalette

        private var onSelectSortKey: @MainActor (UsageRequestSortKey) -> Void
        private var onSelectRequest: @MainActor (TurnKey?) -> Void
        private var onInspectRequest: @MainActor (TurnKey) -> Void
        private var onCopySummary: @MainActor (UsageRequestRecord) -> Void
        private var onFilterModel: @MainActor (String) -> Void
        private var fastRowIndexLookup: (@MainActor (TurnKey) -> Int?)?

        private weak var scrollView: UsageRequestScrollView?
        private weak var tableView: UsageRequestNSTableView?
        private weak var headerView: UsageRequestTableHeaderView?
        private var lastSelectedRow: Int = -1
        private var isSyncingSelectionProgrammatically = false
        private var contextMenuRow: Int = -1

        init(
            requests: [UsageRequestRecord],
            dataRevision: UInt64,
            scrollToTopToken: UInt64,
            selectedKey: TurnKey?,
            visibleColumns: Set<UsageRequestColumnID>,
            activeSortKey: UsageRequestSortKey,
            referenceDate: Date,
            theme: HimalayaTheme,
            isWindowActive: Bool,
            l10n: L10n,
            onSelectSortKey: @escaping @MainActor (UsageRequestSortKey) -> Void,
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
            self.lastVisibleColumns = visibleColumns
            self.orderedColumns = UsageRequestTableColumns.orderedVisibleColumns(from: visibleColumns)
            self.lastActiveSortKey = activeSortKey
            self.referenceDate = referenceDate
            let localRef = UsageViewModel.localYearAndDay(for: referenceDate)
            self.referenceLocalYear = localRef.year
            self.referenceLocalYearDay = localRef.yearDay
            self.lastTheme = theme
            self.lastIsWindowActive = isWindowActive
            self.lastLanguage = l10n.lang
            self.l10n = l10n
            self.currentPalette = UsageRequestTablePalette.resolve(theme: theme)
            self.onSelectSortKey = onSelectSortKey
            self.onSelectRequest = onSelectRequest
            self.onInspectRequest = onInspectRequest
            self.onCopySummary = onCopySummary
            self.onFilterModel = onFilterModel
            self.fastRowIndexLookup = fastRowIndexLookup
        }

        fileprivate func attach(
            scrollView: UsageRequestScrollView,
            tableView: UsageRequestNSTableView,
            headerView: UsageRequestTableHeaderView
        ) {
            self.scrollView = scrollView
            self.tableView = tableView
            self.headerView = headerView
        }

        func syncInitialSelection() {
            guard let key = lastSelectedKey, let tableView else { return }
            if let idx = findRowIndex(for: key) {
                applyProgrammaticSelection(row: idx, tableView: tableView)
            }
        }

        func handleHeaderSortClick(_ key: UsageRequestSortKey) {
            onSelectSortKey(key)
        }

        func update(
            requests: [UsageRequestRecord],
            dataRevision: UInt64,
            scrollToTopToken: UInt64,
            selectedKey: TurnKey?,
            visibleColumns: Set<UsageRequestColumnID>,
            activeSortKey: UsageRequestSortKey,
            referenceDate: Date,
            theme: HimalayaTheme,
            isWindowActive: Bool,
            l10n: L10n,
            onSelectSortKey: @escaping @MainActor (UsageRequestSortKey) -> Void,
            onSelectRequest: @escaping @MainActor (TurnKey?) -> Void,
            onInspectRequest: @escaping @MainActor (TurnKey) -> Void,
            onCopySummary: @escaping @MainActor (UsageRequestRecord) -> Void,
            onFilterModel: @escaping @MainActor (String) -> Void,
            fastRowIndexLookup: (@MainActor (TurnKey) -> Int?)?,
            scrollView: UsageRequestScrollView
        ) {
            self.onSelectSortKey = onSelectSortKey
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
            let columnsChanged = visibleColumns != lastVisibleColumns
            let sortChanged = activeSortKey != lastActiveSortKey
            let themeChanged = theme != lastTheme
            let activeChanged = isWindowActive != lastIsWindowActive
            let languageChanged = l10n.lang != lastLanguage
            let selectionChanged = selectedKey != lastSelectedKey

            self.lastDataRevision = dataRevision
            self.lastScrollToTopToken = scrollToTopToken
            self.lastSelectedKey = selectedKey
            self.lastVisibleColumns = visibleColumns
            self.lastActiveSortKey = activeSortKey
            self.lastTheme = theme
            self.lastIsWindowActive = isWindowActive
            self.lastLanguage = l10n.lang

            if columnsChanged {
                self.orderedColumns = UsageRequestTableColumns.orderedVisibleColumns(from: visibleColumns)
                scrollView.minimumContentWidth = UsageRequestTableColumns.minimumTotalWidth(for: orderedColumns)
            }

            if themeChanged {
                self.currentPalette = UsageRequestTablePalette.resolve(theme: theme)
                scrollView.appearance = NSAppearance(named: theme.isDark ? .darkAqua : .aqua)
            }
            HimalayaOverlayScroller.enforce(on: scrollView, hidden: false)

            if columnsChanged || sortChanged || themeChanged || languageChanged {
                headerView?.configure(
                    columns: orderedColumns,
                    activeSortKey: activeSortKey,
                    l10n: l10n,
                    palette: currentPalette
                )
            }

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
            } else if columnsChanged || themeChanged || activeChanged || languageChanged {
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
                palette: currentPalette
            )
        }

        private func configure(cell: UsageRequestCellView, at row: Int, in tableView: NSTableView) {
            let record = requests[row]
            let isSelected = (tableView.selectedRow == row)
            let isHovered = ((tableView as? UsageRequestNSTableView)?.hoveredRow == row)
            cell.configure(
                record: record,
                columns: orderedColumns,
                showTopDivider: row > 0,
                referenceLocalYear: referenceLocalYear,
                referenceLocalYearDay: referenceLocalYearDay,
                l10n: l10n,
                palette: currentPalette,
                isSelected: isSelected,
                isHovered: isHovered,
                isWindowActive: lastIsWindowActive
            )
        }
    }
}

// MARK: - AppKit Scroll, Sticky Header & Table Subclasses

@MainActor
final class UsageRequestScrollView: NSScrollView {
    var minimumContentWidth: CGFloat = 760 {
        didSet {
            if abs(minimumContentWidth - oldValue) > 0.5 {
                syncColumnWidthIfNeeded()
            }
        }
    }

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
        let targetWidth = max(contentSize.width, minimumContentWidth)
        guard targetWidth > 1 else { return }
        if abs(column.width - targetWidth) > 0.5 || abs(tableView.frame.size.width - targetWidth) > 0.5 {
            column.width = targetWidth
            var frame = tableView.frame
            frame.size.width = targetWidth
            tableView.frame = frame
            if let header = tableView.headerView {
                var hFrame = header.frame
                hFrame.size.width = targetWidth
                header.frame = hFrame
                header.needsLayout = true
            }
        }
    }
}

@MainActor
private final class UsageRequestTableHeaderView: NSTableHeaderView {
    var onSelectSortKey: (@MainActor (UsageRequestSortKey) -> Void)?

    private var columns: [UsageRequestColumnID] = []
    private var activeSortKey: UsageRequestSortKey = .timeDescending
    private var labelsByColumn: [UsageRequestColumnID: NSTextField] = [:]
    private let bottomDividerLayer = CALayer()
    private var columnHitRects: [(UsageRequestSortKey, NSRect)] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.addSublayer(bottomDividerLayer)

        for col in UsageRequestColumnID.allCases {
            let field = NSTextField(labelWithString: "")
            field.font = UsageRequestAssets.headerFont
            field.alignment = UsageRequestTableColumns.alignment(for: col)
            field.lineBreakMode = .byTruncatingTail
            field.maximumNumberOfLines = 1
            field.isBezeled = false
            field.drawsBackground = false
            field.isEditable = false
            field.isSelectable = false
            addSubview(field)
            labelsByColumn[col] = field
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        // Suppress AppKit's default opaque grey NSTableHeaderView chrome; render pure transparent design-system header.
    }

    func configure(
        columns: [UsageRequestColumnID],
        activeSortKey: UsageRequestSortKey,
        l10n: L10n,
        palette: UsageRequestTablePalette
    ) {
        self.columns = columns
        self.activeSortKey = activeSortKey
        layer?.backgroundColor = palette.headerSurfaceCG
        bottomDividerLayer.backgroundColor = palette.borderSubtleCG

        let visibleSet = Set(columns)
        for col in UsageRequestColumnID.allCases {
            guard let field = labelsByColumn[col] else { continue }
            if !visibleSet.contains(col) {
                field.isHidden = true
                continue
            }
            field.isHidden = false
            let baseTitle = l10n.usageRequestColumnLabel(col)
            let colSort = UsageRequestTableColumns.sortKey(for: col)
            let isActiveSort = (colSort != nil && colSort == activeSortKey)
            if isActiveSort {
                let arrow = (activeSortKey == .ttftAscending) ? "↑" : "↓"
                field.stringValue = "\(baseTitle) \(arrow)"
                field.textColor = palette.accentText
                field.font = UsageRequestAssets.headerActiveFont
            } else {
                field.stringValue = baseTitle
                field.textColor = palette.textSecondary
                field.font = UsageRequestAssets.headerFont
            }
        }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        guard w > 1, h > 1 else { return }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let hairline = 1.0 / (window?.backingScaleFactor ?? 2.0)
        bottomDividerLayer.frame = CGRect(x: 0, y: h - hairline, width: w, height: hairline)
        CATransaction.commit()

        let layoutFrames = UsageRequestTableColumns.frames(for: columns, in: w)
        columnHitRects.removeAll(keepingCapacity: true)
        let labelH: CGFloat = 16
        let labelY = floor((h - labelH) / 2.0)

        for entry in layoutFrames {
            if let field = labelsByColumn[entry.column] {
                field.frame = NSRect(x: entry.x, y: labelY, width: entry.width, height: labelH)
            }
            if let sortKey = UsageRequestTableColumns.sortKey(for: entry.column) {
                columnHitRects.append((sortKey, NSRect(x: entry.x - 2, y: 0, width: entry.width + 4, height: h)))
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        for (sortKey, rect) in columnHitRects where rect.contains(pt) {
            onSelectSortKey?(sortKey)
            return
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

// MARK: - Pure AppKit Reusable Cell (Fixed 38pt Single-Line CC Switch Multi-Column)

@MainActor
private final class UsageRequestCellView: NSTableCellView {
    private let highlightLayer = CALayer()
    private let topDividerLayer = CALayer()

    private var labelsByColumn: [UsageRequestColumnID: NSTextField] = [:]
    private var visibleColumns: [UsageRequestColumnID] = []
    private var showTopDivider: Bool = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false

        highlightLayer.cornerRadius = 6
        layer?.addSublayer(highlightLayer)
        layer?.addSublayer(topDividerLayer)

        for col in UsageRequestColumnID.allCases {
            let font: NSFont
            switch col {
            case .time:
                font = UsageRequestAssets.timeFont
            case .model:
                font = UsageRequestAssets.modelMonoFont
            case .cost:
                font = UsageRequestAssets.costFont
            case .hitRate:
                font = UsageRequestAssets.metricSemiboldFont
            default:
                font = UsageRequestAssets.metricRegularFont
            }
            let field = Self.makeLabel(font: font, alignment: UsageRequestTableColumns.alignment(for: col))
            if col == .model {
                field.lineBreakMode = .byTruncatingMiddle
            }
            addSubview(field)
            labelsByColumn[col] = field
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isFlipped: Bool { true }

    func configure(
        record: UsageRequestRecord,
        columns: [UsageRequestColumnID],
        showTopDivider: Bool,
        referenceLocalYear: Int32,
        referenceLocalYearDay: Int32,
        l10n: L10n,
        palette: UsageRequestTablePalette,
        isSelected: Bool,
        isHovered: Bool,
        isWindowActive: Bool
    ) {
        self.visibleColumns = columns
        self.showTopDivider = showTopDivider
        let visibleSet = Set(columns)

        for col in UsageRequestColumnID.allCases {
            guard let field = labelsByColumn[col] else { continue }
            if !visibleSet.contains(col) {
                field.isHidden = true
                continue
            }
            field.isHidden = false
            switch col {
            case .time:
                let timeText = UsageViewModel.formatLocalRequestRowTime(
                    record.timestamp,
                    referenceYear: referenceLocalYear,
                    referenceYearDay: referenceLocalYearDay
                )
                Self.setText(field, timeText)
                field.textColor = palette.textSecondary

            case .model:
                Self.setText(field, record.effectiveDisplayModelID)
                field.textColor = palette.textPrimary

            case .cost:
                if record.isPriced {
                    Self.setText(field, UsageViewModel.formatDetailedCostUSD(record.totalCostUSD))
                    field.textColor = palette.textPrimary
                } else {
                    Self.setText(field, l10n.usageUnpricedShort)
                    field.textColor = palette.statusAmber
                }

            case .freshInput:
                Self.setText(field, UsageViewModel.formatCCSwitchTokens(record.inputTokens))
                field.textColor = palette.textPrimary

            case .output:
                Self.setText(field, UsageViewModel.formatCCSwitchTokens(record.outputTokens))
                field.textColor = palette.textPrimary

            case .cacheRead:
                Self.setText(field, UsageViewModel.formatCCSwitchTokens(record.cacheReadTokens))
                field.textColor = record.cacheReadTokens > 0 ? palette.textPrimary : palette.textTertiary

            case .cacheWrite:
                Self.setText(field, UsageViewModel.formatCCSwitchTokens(record.cacheWriteTokens))
                field.textColor = record.cacheWriteTokens > 0 ? palette.textPrimary : palette.textTertiary

            case .hitRate:
                let tone = UsageCacheTone.classify(record.cacheHitRate)
                Self.setText(field, UsageViewModel.formatCCSwitchHitRate(record.cacheHitRate))
                field.textColor = palette.cacheColor(for: tone)

            case .speed:
                let text = UsageViewModel.formatCCSwitchEstimatedSpeed(record.estimatedTokensPerSecond)
                Self.setText(field, text)
                field.textColor = record.estimatedTokensPerSecond != nil ? palette.textSecondary : palette.textTertiary

            case .firstToken:
                let text = UsageViewModel.formatCCSwitchSeconds(record.ttftMs.map(Double.init))
                Self.setText(field, text)
                field.textColor = record.ttftMs != nil ? palette.textSecondary : palette.textTertiary

            case .duration:
                let text = UsageViewModel.formatCCSwitchSeconds(record.totalDurationMs.map(Double.init))
                Self.setText(field, text)
                field.textColor = record.totalDurationMs != nil ? palette.textSecondary : palette.textTertiary
            }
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

        let padX = UsageRequestTableColumns.rowHorizontalPadding

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        let hairline = 1.0 / (window?.backingScaleFactor ?? 2.0)
        topDividerLayer.frame = CGRect(x: padX, y: 0, width: max(0, w - padX * 2), height: hairline)
        highlightLayer.frame = CGRect(x: 2, y: 2, width: max(0, w - 4), height: max(0, h - 4))

        let layoutFrames = UsageRequestTableColumns.frames(for: visibleColumns, in: w)
        let labelH: CGFloat = 17
        let labelY = floor((h - labelH) / 2.0)
        for entry in layoutFrames {
            if let field = labelsByColumn[entry.column] {
                field.frame = NSRect(x: entry.x, y: labelY, width: entry.width, height: labelH)
            }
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
    static let headerFont = NSFont.systemFont(ofSize: 11, weight: .medium)
    static let headerActiveFont = NSFont.systemFont(ofSize: 11, weight: .semibold)
    static let timeFont = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
    static let modelMonoFont = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .medium)
    static let metricRegularFont = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
    static let metricSemiboldFont = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold)
    static let costFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
}

@MainActor
private struct UsageRequestTablePalette {
    let textPrimary: NSColor
    let textSecondary: NSColor
    let textTertiary: NSColor
    let accentText: NSColor
    let statusGreen: NSColor
    let statusAmber: NSColor
    let statusRed: NSColor
    let headerSurfaceCG: CGColor
    let borderSubtleCG: CGColor
    let hoverNeutralCG: CGColor
    let selectedNeutralCG: CGColor
    let selectedAccentCG: CGColor
    let clearCG: CGColor

    static func resolve(theme: HimalayaTheme) -> UsageRequestTablePalette {
        let isDark = theme.isDark
        let accentNS = NSColor(theme.accent)
        return UsageRequestTablePalette(
            textPrimary: NSColor(HimalayaColor.textPrimary(isDark)),
            textSecondary: NSColor(HimalayaColor.textSecondary(isDark)),
            textTertiary: NSColor(HimalayaColor.textTertiary(isDark)),
            accentText: accentNS,
            statusGreen: NSColor(HimalayaColor.statusGreen(isDark)),
            statusAmber: NSColor(HimalayaColor.statusAmber(isDark)),
            statusRed: NSColor(HimalayaColor.statusRed(isDark)),
            headerSurfaceCG: NSColor(HimalayaColor.cardSurface(isDark)).cgColor,
            borderSubtleCG: NSColor(HimalayaColor.borderSubtle(isDark)).cgColor,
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

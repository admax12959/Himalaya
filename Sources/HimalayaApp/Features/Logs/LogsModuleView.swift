import Foundation
import HimalayaCore
import HimalayaDesign
import SwiftUI

public struct LogsModuleView: View {
    @Bindable public var viewModel: LogsViewModel
    public let l10n: L10n

    private static let maxDisplayedEntries = 300

    public init(viewModel: LogsViewModel, l10n: L10n) {
        self.viewModel = viewModel
        self.l10n = l10n
    }

    public var body: some View {
        let filtered = viewModel.filteredEntries
        let displayedSlice = Array(filtered.prefix(Self.maxDisplayedEntries))
        let rows = LogRowItem.makeItems(
            from: displayedSlice,
            formattedTimeFor: { entry in viewModel.formattedTimestamp(for: entry) },
            l10n: l10n
        )

        HimalayaScrollView {
            VStack(alignment: .leading, spacing: 18) {
                LogsHeaderCardView(
                    viewModel: viewModel,
                    visibleEntryCount: filtered.count,
                    l10n: l10n
                )

                LogsFilterCardView(
                    viewModel: viewModel,
                    l10n: l10n
                )

                LogsStreamCardView(
                    rows: rows,
                    totalFilteredCount: filtered.count,
                    copiedEntryID: viewModel.copiedEntryID,
                    l10n: l10n
                ) { entry in
                    viewModel.copySingleEntry(entry)
                }
            }
            .padding(.horizontal, 28)
            .padding(.vertical, 20)
            .frame(maxWidth: 680, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .onAppear {
            viewModel.setVisible(true)
        }
        .onDisappear {
            viewModel.setVisible(false)
        }
    }
}

// MARK: - Top Header Card

private struct LogsHeaderCardView: View {
    let viewModel: LogsViewModel
    let visibleEntryCount: Int
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark
        let pillShape = Capsule(style: .circular)

        ConcentricCard {
            HStack(spacing: 12) {
                HStack(spacing: 10) {
                    LogsModuleMark(size: 20, isSelected: true)

                    Text(l10n.moduleLogs)
                        .font(.system(size: 20, weight: .bold))
                        .foregroundStyle(HimalayaColor.textPrimary(isDark))
                        .fixedSize(horizontal: true, vertical: false)

                    HStack(spacing: 6) {
                        Text(verbatim: "\(viewModel.entryCount) / \(viewModel.capacity)")
                            .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(HimalayaColor.textSecondary(isDark))
                            .lineLimit(1)

                        if viewModel.evictedCount > 0 {
                            Text(verbatim: "·")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                                .lineLimit(1)
                            Text(verbatim: l10n.logsOverwritten(viewModel.evictedCount))
                                .font(.system(size: 11, weight: .medium, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }
                    .padding(.horizontal, 9)
                    .frame(height: HimalayaControlHeight.badge)
                    .background(HimalayaColor.segmentedTrack(isDark), in: pillShape)
                    .overlay(pillShape.strokeBorder(HimalayaColor.borderSubtle(isDark), lineWidth: 1))
                }

                Spacer(minLength: 8)

                HStack(spacing: 6) {
                    HimalayaSecondaryButton(
                        l10n.logsCopy,
                        systemImage: "doc.on.doc",
                        isConfirmed: viewModel.isCopyConfirmed,
                        isDisabled: visibleEntryCount == 0
                    ) {
                        viewModel.copyVisibleLogs()
                    }

                    HimalayaIconButton(
                        systemImage: "folder",
                        helpText: l10n.logsRevealInFinder
                    ) {
                        viewModel.revealLogFile()
                    }

                    HimalayaIconButton(
                        systemImage: "trash",
                        helpText: l10n.logsClear,
                        isConfirmed: viewModel.isClearConfirmed
                    ) {
                        viewModel.clearLogs()
                    }
                }
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 2)
        }
    }
}

// MARK: - Card 01 · Global Level & Filters

private struct CategoryMenuOption: Identifiable, Sendable, Equatable {
    let id: String
    let category: AppLogCategory?
    let title: String

    nonisolated static func allOptions(l10n: L10n) -> [CategoryMenuOption] {
        var result: [CategoryMenuOption] = [
            CategoryMenuOption(id: "all", category: nil, title: l10n.logsAllCategories)
        ]
        result.reserveCapacity(AppLogCategory.allCases.count + 1)
        for category in AppLogCategory.allCases {
            result.append(
                CategoryMenuOption(
                    id: category.rawValue,
                    category: category,
                    title: l10n.logCategoryName(category)
                )
            )
        }
        return result
    }
}

private struct LevelFilterMenuOption: Identifiable, Sendable, Equatable {
    let id: Int
    let level: AppLogLevel?
    let title: String

    nonisolated static func allOptions(l10n: L10n) -> [LevelFilterMenuOption] {
        var result: [LevelFilterMenuOption] = [
            LevelFilterMenuOption(id: -1, level: nil, title: l10n.logsAllLevels)
        ]
        result.reserveCapacity(AppLogLevel.allCases.count + 1)
        for level in AppLogLevel.allCases {
            result.append(
                LevelFilterMenuOption(
                    id: level.rawValue,
                    level: level,
                    title: level.displayName
                )
            )
        }
        return result
    }
}

private struct LogsFilterCardView: View {
    @Bindable var viewModel: LogsViewModel
    let l10n: L10n

    var body: some View {
        let levelOptions: [HimalayaSegmentedOption<AppLogLevel>] = [
            HimalayaSegmentedOption(.debug, title: AppLogLevel.debug.displayName),
            HimalayaSegmentedOption(.info, title: AppLogLevel.info.displayName),
            HimalayaSegmentedOption(.warning, title: AppLogLevel.warning.displayName),
            HimalayaSegmentedOption(.error, title: AppLogLevel.error.displayName)
        ]
        let categoryOptions = CategoryMenuOption.allOptions(l10n: l10n)
        let filterLevelOptions = LevelFilterMenuOption.allOptions(l10n: l10n)
        let selectedCategoryTitle = viewModel.selectedCategory.map { l10n.logCategoryName($0) } ?? l10n.logsAllCategories
        let selectedFilterLevelTitle = viewModel.filterLevel?.displayName ?? l10n.logsAllLevels

        let onSelectCategory: @MainActor @Sendable (AppLogCategory?) -> Void = { category in
            viewModel.selectedCategory = category
        }
        let onSelectFilterLevel: @MainActor @Sendable (AppLogLevel?) -> Void = { level in
            viewModel.filterLevel = level
        }

        VStack(alignment: .leading, spacing: 0) {
            HimalayaSectionHeader(index: "01", title: l10n.logsSectionFilter)
            ConcentricCard {
                LabeledRow(l10n.logsGlobalLevel) {
                    HimalayaSegmentedControl(
                        options: levelOptions,
                        selection: $viewModel.globalLogLevel
                    )
                }

                HimalayaRowDivider()

                HStack(spacing: 8) {
                    HimalayaMenuButton(selectedCategoryTitle) {
                        ForEach(categoryOptions) { @Sendable option in
                            CategoryMenuItemButton(option: option, onSelect: onSelectCategory)
                        }
                    }
                    .frame(width: 144)

                    HimalayaMenuButton(selectedFilterLevelTitle) {
                        ForEach(filterLevelOptions) { @Sendable option in
                            LevelFilterMenuItemButton(option: option, onSelect: onSelectFilterLevel)
                        }
                    }
                    .frame(width: 118)

                    TextField(l10n.logsSearchPlaceholder, text: $viewModel.searchQuery)
                        .autocorrectionDisabled(true)
                        .himalayaInputChrome()
                }
                .padding(.horizontal, 4)
                .frame(minHeight: HimalayaControlHeight.rowMin)
            }
        }
    }
}

private struct CategoryMenuItemButton: View {
    let option: CategoryMenuOption
    let onSelect: @MainActor @Sendable (AppLogCategory?) -> Void

    nonisolated init(
        option: CategoryMenuOption,
        onSelect: @escaping @MainActor @Sendable (AppLogCategory?) -> Void
    ) {
        self.option = option
        self.onSelect = onSelect
    }

    var body: some View {
        Button(option.title) {
            onSelect(option.category)
        }
    }
}

private struct LevelFilterMenuItemButton: View {
    let option: LevelFilterMenuOption
    let onSelect: @MainActor @Sendable (AppLogLevel?) -> Void

    nonisolated init(
        option: LevelFilterMenuOption,
        onSelect: @escaping @MainActor @Sendable (AppLogLevel?) -> Void
    ) {
        self.option = option
        self.onSelect = onSelect
    }

    var body: some View {
        Button(option.title) {
            onSelect(option.level)
        }
    }
}

// MARK: - Card 02 · Flattened DisplayLink-Safe Log Stream

private struct LogRowItem: Identifiable, Sendable, Equatable {
    let id: UInt64
    let entry: AppLogEntry
    let formattedTime: String
    let levelCode: String
    let level: AppLogLevel
    let categoryLabel: String
    let sourceLabel: String
    let message: String
    let showTopDivider: Bool

    @MainActor
    static func makeItems(
        from entries: [AppLogEntry],
        formattedTimeFor: (AppLogEntry) -> String,
        l10n: L10n
    ) -> [LogRowItem] {
        var result: [LogRowItem] = []
        result.reserveCapacity(entries.count)

        for (index, entry) in entries.enumerated() {
            result.append(
                LogRowItem(
                    id: entry.id,
                    entry: entry,
                    formattedTime: formattedTimeFor(entry),
                    levelCode: entry.level.shortCode,
                    level: entry.level,
                    categoryLabel: l10n.logCategoryName(entry.category),
                    sourceLabel: entry.source,
                    message: entry.message,
                    showTopDivider: index > 0
                )
            )
        }
        return result
    }
}

private struct LogsStreamCardView: View {
    let rows: [LogRowItem]
    let totalFilteredCount: Int
    let copiedEntryID: UInt64?
    let l10n: L10n
    let onCopyEntry: @MainActor @Sendable (AppLogEntry) -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark
        let activeCopiedID = copiedEntryID
        let copyHelp = l10n.logsCopyEntry
        let copyHandler = onCopyEntry

        VStack(alignment: .leading, spacing: 0) {
            HimalayaSectionHeader(index: "02", title: l10n.logsSectionStream)
            ConcentricCard {
                if rows.isEmpty {
                    HStack(spacing: 8) {
                        Spacer()
                        HimalayaIcon("text.alignleft", size: 13)
                            .foregroundStyle(HimalayaColor.textTertiary(isDark))
                        Text(l10n.logsEmpty)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(HimalayaColor.textTertiary(isDark))
                        Spacer()
                    }
                    .frame(minHeight: 72)
                } else {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(rows) { @Sendable row in
                            LogEntryRowView(
                                row: row,
                                isDark: isDark,
                                isCopied: activeCopiedID == row.id,
                                copyHelpText: copyHelp,
                                onCopy: copyHandler
                            )
                        }
                    }

                    if totalFilteredCount > rows.count {
                        HimalayaRowDivider()
                            .padding(.top, 4)

                        HStack {
                            Spacer()
                            Text(verbatim: l10n.logsShowingLatest(rows.count, total: totalFilteredCount))
                                .font(.system(size: 11, weight: .medium, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                            Spacer()
                        }
                        .padding(.top, 8)
                        .padding(.bottom, 2)
                    }
                }
            }
        }
    }
}

private struct LogEntryRowView: View, Equatable {
    let row: LogRowItem
    let isDark: Bool
    let isCopied: Bool
    let copyHelpText: String
    let onCopy: @MainActor @Sendable (AppLogEntry) -> Void

    @State private var isHovered = false

    nonisolated init(
        row: LogRowItem,
        isDark: Bool,
        isCopied: Bool,
        copyHelpText: String,
        onCopy: @escaping @MainActor @Sendable (AppLogEntry) -> Void
    ) {
        self.row = row
        self.isDark = isDark
        self.isCopied = isCopied
        self.copyHelpText = copyHelpText
        self.onCopy = onCopy
    }

    nonisolated static func == (lhs: LogEntryRowView, rhs: LogEntryRowView) -> Bool {
        lhs.row == rhs.row
            && lhs.isDark == rhs.isDark
            && lhs.isCopied == rhs.isCopied
            && lhs.copyHelpText == rhs.copyHelpText
    }

    var body: some View {
        let rowShape = RoundedRectangle(cornerRadius: HimalayaRadius.cardInner, style: .continuous)
        let badgeStyle = Self.levelBadgeStyle(for: row.level, isDark: isDark)

        VStack(alignment: .leading, spacing: 0) {
            if row.showTopDivider {
                HimalayaRowDivider()
            }

            Button(action: triggerCopy) {
                HStack(alignment: .top, spacing: 8) {
                    Text(verbatim: row.formattedTime)
                        .font(.system(size: 11, weight: .regular, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(HimalayaColor.textTertiary(isDark))
                        .frame(width: 82, alignment: .leading)
                        .padding(.top, 2)

                    Text(verbatim: row.levelCode)
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(badgeStyle.foreground)
                        .frame(width: 34, height: 18)
                        .background(
                            badgeStyle.background,
                            in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                        )
                        .padding(.top, 1)

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(row.categoryLabel)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(HimalayaColor.textSecondary(isDark))

                            Text(verbatim: "·")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(HimalayaColor.textTertiary(isDark))

                            Text(verbatim: row.sourceLabel)
                                .font(.system(size: 11, weight: .medium, design: .monospaced))
                                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }

                        Text(verbatim: row.message)
                            .font(.system(size: 12, weight: .regular, design: .monospaced))
                            .foregroundStyle(HimalayaColor.textPrimary(isDark))
                            .fixedSize(horizontal: false, vertical: true)
                            .multilineTextAlignment(.leading)
                    }

                    Spacer(minLength: 6)

                    HimalayaIcon(isCopied ? "checkmark" : "doc.on.doc", size: 11)
                        .foregroundStyle(
                            isCopied
                                ? HimalayaColor.statusGreen(isDark)
                                : HimalayaColor.textTertiary(isDark)
                        )
                        .opacity(isCopied || isHovered ? 1 : 0)
                        .padding(.top, 3)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
                .background(
                    isHovered ? HimalayaColor.hoverNeutral(isDark) : Color.clear,
                    in: rowShape
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(HimalayaPressButtonStyle())
            .focusEffectDisabled()
            .help(copyHelpText)
            .onHover { isHovered = $0 }
        }
    }

    private func triggerCopy() {
        HimalayaHaptics.tap()
        onCopy(row.entry)
    }

    private static func levelBadgeStyle(
        for level: AppLogLevel,
        isDark: Bool
    ) -> (foreground: Color, background: Color) {
        switch level {
        case .debug:
            return (
                HimalayaColor.textTertiary(isDark),
                HimalayaColor.segmentedTrack(isDark)
            )
        case .info:
            let tint = HimalayaTheme.accentColor(for: .glacier, isDark: isDark)
            return (tint, tint.opacity(isDark ? 0.18 : 0.11))
        case .warning:
            let tint = HimalayaColor.statusAmber(isDark)
            return (tint, tint.opacity(isDark ? 0.20 : 0.13))
        case .error:
            let tint = HimalayaColor.statusRed(isDark)
            return (tint, tint.opacity(isDark ? 0.22 : 0.13))
        }
    }
}

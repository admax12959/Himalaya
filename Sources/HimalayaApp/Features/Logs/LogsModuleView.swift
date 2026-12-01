import Foundation
import HimalayaCore
import HimalayaDesign
import SwiftUI

public struct LogsModuleView: View {
    @Bindable public var viewModel: LogsViewModel
    public let l10n: L10n

    public init(viewModel: LogsViewModel, l10n: L10n) {
        self.viewModel = viewModel
        self.l10n = l10n
    }

    public var body: some View {
        let entries = viewModel.cachedFilteredEntries

        VStack(alignment: .leading, spacing: 14) {
            LogsHeaderCardView(
                viewModel: viewModel,
                visibleEntryCount: entries.count,
                l10n: l10n
            )

            LogsFilterCardView(
                viewModel: viewModel,
                l10n: l10n
            )

            LogsStreamCardView(
                entries: entries,
                filterRevision: viewModel.filterRevision,
                copiedEntryID: viewModel.copiedEntryID,
                l10n: l10n,
                formattedTimeFor: { entry in viewModel.formattedTimestamp(for: entry) },
                onCopyEntry: { entry in viewModel.copySingleEntry(entry) }
            )
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 20)
        .frame(maxWidth: 680, maxHeight: .infinity, alignment: .topLeading)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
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

// MARK: - Card 02 · Fixed-Viewport Virtualized Native Log Stream

private struct LogsStreamCardView: View {
    let entries: [AppLogEntry]
    let filterRevision: UInt64
    let copiedEntryID: UInt64?
    let l10n: L10n
    let formattedTimeFor: @MainActor (AppLogEntry) -> String
    let onCopyEntry: @MainActor (AppLogEntry) -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark

        VStack(alignment: .leading, spacing: 0) {
            HimalayaSectionHeader(index: "02", title: l10n.logsSectionStream)
            ConcentricCard {
                if entries.isEmpty {
                    VStack {
                        Spacer(minLength: 0)
                        HStack(spacing: 8) {
                            Spacer(minLength: 0)
                            HimalayaIcon("text.alignleft", size: 13)
                                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                            Text(l10n.logsEmpty)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                            Spacer(minLength: 0)
                        }
                        Spacer(minLength: 0)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    LogStreamTableView(
                        entries: entries,
                        filterRevision: filterRevision,
                        isDark: isDark,
                        copiedEntryID: copiedEntryID,
                        l10n: l10n,
                        formattedTimeFor: formattedTimeFor,
                        onCopyEntry: onCopyEntry
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipShape(RoundedRectangle(cornerRadius: HimalayaRadius.cardInner, style: .continuous))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

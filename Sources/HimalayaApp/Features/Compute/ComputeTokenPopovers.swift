import AppKit
import HimalayaCore
import HimalayaDesign
import SwiftUI

// MARK: - 280pt Token Popover Router (180ms Coyote Time + ? Help Explainers)

struct ComputeTokenPopoverRouter: View {
    let token: ComputePopoverToken
    @Bindable var viewModel: ComputeViewModel
    let l10n: L10n

    var body: some View {
        switch token {
        case .gpu:
            ComputeGPUPopoverView(viewModel: viewModel, l10n: l10n)
        case .drive:
            ComputeDrivePopoverView(viewModel: viewModel, l10n: l10n)
        case .model:
            ComputeModelPopoverView(viewModel: viewModel, l10n: l10n)
        case .hotSwapModel:
            ComputeHotSwapModelPopover(viewModel: viewModel, l10n: l10n)
        case .port, .cloudflare:
            ComputePortPopoverView(viewModel: viewModel, l10n: l10n)
        case .idleTimeout:
            ComputeIdlePopoverView(viewModel: viewModel, l10n: l10n)
        case .shutdownAction:
            ComputeShutdownPopoverView(viewModel: viewModel, l10n: l10n)
        case .connectionHealth:
            ComputeConnectionHealthPopoverView(viewModel: viewModel, l10n: l10n)
        case .codingAgents:
            ComputeCodingAgentsPopoverView(viewModel: viewModel, l10n: l10n)
        case .sniperSchedule:
            EmptyView()
        }
    }
}

// MARK: - 1. GPU Popover

private struct ComputeGPUPopoverView: View {
    @Bindable var viewModel: ComputeViewModel
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme
    @State private var localRequire80GB = false
    @State private var localRequestHighMem = false

    var body: some View {
        let isDark = colorScheme == .dark
        let isBusy = viewModel.pipelineMachine.isBusy
        let accentColor = theme.accent
        let selectedGPU = viewModel.draftConfig.accelerator
        let rateUnit = l10n.computeCUPerHourUnit
        let onSelectGPU: @MainActor @Sendable (ColabAccelerator) -> Void = { [viewModel] gpu in
            viewModel.selectAccelerator(gpu)
            if !gpu.supports80GBStrictFilter {
                viewModel.sendUXEvent(.closePopover)
            }
        }

        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(l10n.computePopGPUTitle)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                Spacer()
                HimalayaHelpPopoverTrigger(
                    accessibilityLabel: l10n.computePopGPUTitle,
                    helpText: l10n.computePopGPUTitle,
                    arrowEdge: .trailing
                ) {
                    Text(l10n.computePopGPUTip)
                        .font(.system(size: 12))
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(width: 240, alignment: .leading)
                        .padding(12)
                        .onHover { hovering in
                            if hovering {
                                viewModel.sendUXEvent(.pointerEnteredPopoverOrAnchor(.gpu))
                            }
                        }
                }
            }
            .padding(.horizontal, 6)

            ForEach(ColabAccelerator.allCases) { @Sendable gpu in
                ComputeGPUOptionRow(
                    gpu: gpu,
                    isSelected: selectedGPU == gpu,
                    rateUnit: rateUnit,
                    isDark: isDark,
                    accent: accentColor
                ) {
                    onSelectGPU(gpu)
                }
            }

            if selectedGPU.supports80GBStrictFilter {
                HimalayaRowDivider()
                HStack(spacing: 8) {
                    Text(l10n.computePopA100StrictToggle)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(HimalayaColor.textPrimary(isDark))
                    Spacer()
                    Toggle(
                        l10n.computePopA100StrictToggle,
                        isOn: $localRequire80GB
                    )
                    .labelsHidden()
                    .toggleStyle(HimalayaSwitchToggleStyle())
                    .disabled(isBusy)
                }
                .padding(.horizontal, 6)
            }

            if selectedGPU.supportsHighMem {
                HStack(spacing: 8) {
                    Text(l10n.computePopHighMemToggle)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(HimalayaColor.textPrimary(isDark))
                    Spacer()
                    Toggle(
                        l10n.computePopHighMemToggle,
                        isOn: $localRequestHighMem
                    )
                    .labelsHidden()
                    .toggleStyle(HimalayaSwitchToggleStyle())
                    .disabled(isBusy)
                }
                .padding(.horizontal, 6)
            }
        }
        .padding(10)
        .frame(width: 280)
        .onAppear {
            localRequire80GB = viewModel.draftConfig.require80GB
            localRequestHighMem = viewModel.draftConfig.requestHighMem
        }
        .onChange(of: viewModel.draftConfig.require80GB) { _, external in
            if localRequire80GB != external {
                localRequire80GB = external
            }
        }
        .onChange(of: localRequire80GB) { _, next in
            guard next != viewModel.draftConfig.require80GB else { return }
            viewModel.setRequire80GB(next)
            if localRequire80GB != viewModel.draftConfig.require80GB {
                localRequire80GB = viewModel.draftConfig.require80GB
            }
        }
        .onChange(of: viewModel.draftConfig.requestHighMem) { _, external in
            if localRequestHighMem != external {
                localRequestHighMem = external
            }
        }
        .onChange(of: localRequestHighMem) { _, next in
            guard next != viewModel.draftConfig.requestHighMem else { return }
            viewModel.setRequestHighMem(next)
            if localRequestHighMem != viewModel.draftConfig.requestHighMem {
                localRequestHighMem = viewModel.draftConfig.requestHighMem
            }
        }
    }
}

private struct ComputeGPUOptionRow: View {
    let gpu: ColabAccelerator
    let isSelected: Bool
    let rateUnit: String
    let isDark: Bool
    let accent: Color
    let onSelect: @MainActor @Sendable () -> Void

    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    nonisolated init(
        gpu: ColabAccelerator,
        isSelected: Bool,
        rateUnit: String,
        isDark: Bool,
        accent: Color,
        onSelect: @escaping @MainActor @Sendable () -> Void
    ) {
        self.gpu = gpu
        self.isSelected = isSelected
        self.rateUnit = rateUnit
        self.isDark = isDark
        self.accent = accent
        self.onSelect = onSelect
    }

    var body: some View {
        let rateStr = String(format: "%.1f", gpu.estimatedCUPerHour)
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)

        Button(action: onSelect) {
            HStack(spacing: 8) {
                HimalayaIcon("checkmark", size: 11)
                    .foregroundStyle(accent)
                    .opacity(isSelected ? 1 : 0)
                    .frame(width: 14)
                    .accessibilityHidden(true)

                Text("\(gpu.cliFlagValue) · \(Int(gpu.nominalVRAMGB)) GB")
                    .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))

                Spacer()

                Text("\(rateStr) \(rateUnit)")
                    .font(.system(size: 11.5))
                    .monospacedDigit()
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
            }
            .padding(.horizontal, 8)
            .frame(minHeight: 34)
            .background(
                (isHovered || isSelected) ? HimalayaColor.selectedNeutral(isDark) : Color.clear,
                in: shape
            )
            .overlay(HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .focused($isFocused)
        .onHover { isHovered = $0 }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }
}

// MARK: - 2. Google Drive Popover

private struct ComputeDrivePopoverView: View {
    @Bindable var viewModel: ComputeViewModel
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme

    var body: some View {
        let isDark = colorScheme == .dark
        let mountDrive = viewModel.draftConfig.mountDrive

        VStack(alignment: .leading, spacing: 6) {
            Text(l10n.computePopDriveTitle)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                .padding(.horizontal, 6)

            ComputeChoiceOptionRow(
                title: l10n.computeTokenMountDrive,
                subtitle: l10n.computePopDriveMountSub,
                isSelected: mountDrive,
                isDark: isDark,
                accent: theme.accent
            ) {
                viewModel.setMountDrive(true)
                viewModel.sendUXEvent(.closePopover)
            }

            ComputeChoiceOptionRow(
                title: l10n.computeTokenNoDrive,
                subtitle: l10n.computePopDriveSkipSub,
                isSelected: !mountDrive,
                isDark: isDark,
                accent: theme.accent
            ) {
                viewModel.setMountDrive(false)
                viewModel.sendUXEvent(.closePopover)
            }
        }
        .padding(10)
        .frame(width: 280)
    }
}

// MARK: - 3. Model & Quantization Popover (Favorites + Custom Models + Live HF Search)

private struct ComputeModelPopoverRowItem: Identifiable, Sendable, Equatable {
    enum Kind: Sendable, Equatable {
        case builtIn(ComputeModelSpec)
        case custom(ComputeCustomModelEntry)
    }

    let id: String
    let kind: Kind
    let title: String
    let subtitle: String?
    let tokenBadge: String?
    let isSelected: Bool
    let isFavorite: Bool
}

private struct ComputeModelPopoverView: View {
    @Bindable var viewModel: ComputeViewModel
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var searchText = ""
    @State private var localQuantization: QuantizationPreset = .auto
    @State private var isAddCustomExpanded = false
    @State private var customRepoDraft = ""
    @State private var customAliasDraft = ""
    @State private var showCustomRepoValidationError = false

    var body: some View {
        let isDark = colorScheme == .dark
        let accentColor = theme.accent
        let recipe = viewModel.draftConfig.recipe
        let allBuiltInModels = ComputeModelCatalog.models(for: recipe)
        let savedCustoms = viewModel.savedCustomModels(for: recipe)
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let activeModelID = viewModel.draftConfig.modelID
        let activeCustomRepo = viewModel.draftConfig.customModelRepoID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasCustomRepo = activeCustomRepo.map { !$0.isEmpty } ?? false
        let isValidCustomQuery = ComputeCustomModelEntry.normalizedRepoID(query) != nil
        let queryAlreadySaved = isValidCustomQuery && savedCustoms.contains { $0.repoID == query }
        let blankName = l10n.computeBlankNotebookName
        let tokenBadgeLabel = l10n.computePopRequiresTokenBadge

        let matchesQuery: (String, String?) -> Bool = { title, subtitle in
            guard !query.isEmpty else { return true }
            if title.localizedCaseInsensitiveContains(query) { return true }
            if let subtitle, subtitle.localizedCaseInsensitiveContains(query) { return true }
            return false
        }

        let builtInItems: [ComputeModelPopoverRowItem] = allBuiltInModels.compactMap { model in
            let title = model.id == "nb-blank" ? blankName : model.displayName
            guard matchesQuery(title, model.hfRepoID) else { return nil }
            return ComputeModelPopoverRowItem(
                id: "builtin:\(model.id)",
                kind: .builtIn(model),
                title: title,
                subtitle: nil,
                tokenBadge: model.requiresHFToken ? tokenBadgeLabel : nil,
                isSelected: !hasCustomRepo && activeModelID == model.id,
                isFavorite: viewModel.isFavoriteBuiltInModel(model.id)
            )
        }

        let customItems: [ComputeModelPopoverRowItem] = savedCustoms.compactMap { entry in
            guard matchesQuery(entry.displayName, entry.repoID) else { return nil }
            let subtitle: String? = entry.displayName == entry.repoID ? nil : entry.repoID
            return ComputeModelPopoverRowItem(
                id: "custom:\(entry.id)",
                kind: .custom(entry),
                title: entry.displayName,
                subtitle: subtitle,
                tokenBadge: nil,
                isSelected: hasCustomRepo && activeCustomRepo == entry.repoID,
                isFavorite: viewModel.isFavoriteCustomModel(repoID: entry.repoID, recipe: recipe)
            )
        }

        // Partition into 3 non-overlapping groups: Favorites (custom first, then built-in) -> My Custom -> Built-in Presets
        let favoriteItems = customItems.filter(\.isFavorite) + builtInItems.filter(\.isFavorite)
        let nonFavoriteCustomItems = customItems.filter { !$0.isFavorite }
        let nonFavoriteBuiltInItems = builtInItems.filter { !$0.isFavorite }
        let hasAnyLocalMatch = !favoriteItems.isEmpty || !nonFavoriteCustomItems.isEmpty || !nonFavoriteBuiltInItems.isEmpty

        let onSelectItem: @MainActor @Sendable (ComputeModelPopoverRowItem) -> Void = { [viewModel] item in
            switch item.kind {
            case .builtIn(let model):
                viewModel.selectBuiltInModel(model)
            case .custom(let entry):
                viewModel.selectCustomModelRepo(entry.repoID)
            }
            if recipe != .llm {
                viewModel.sendUXEvent(.closePopover)
            }
        }
        let onToggleFavorite: @MainActor @Sendable (ComputeModelPopoverRowItem) -> Void = { [viewModel] item in
            HimalayaHaptics.tap()
            switch item.kind {
            case .builtIn(let model):
                viewModel.toggleFavoriteBuiltInModel(model.id)
            case .custom(let entry):
                viewModel.toggleFavoriteCustomModel(repoID: entry.repoID, displayName: entry.displayName, recipe: entry.recipe)
            }
        }
        let onDeleteCustom: @MainActor @Sendable (ComputeCustomModelEntry) -> Void = { [viewModel] entry in
            HimalayaHaptics.tap()
            viewModel.removeCustomModel(repoID: entry.repoID, recipe: entry.recipe)
        }
        let applyCustomRepo: @MainActor @Sendable (String) -> Void = { [viewModel] repo in
            _ = viewModel.addCustomModel(repoID: repo, displayName: nil, recipe: recipe, selectImmediately: true)
            if recipe != .llm {
                viewModel.sendUXEvent(.closePopover)
            }
        }
        let toggleFavoriteHFResult: @MainActor @Sendable (String) -> Void = { [viewModel] repo in
            HimalayaHaptics.tap()
            viewModel.toggleFavoriteCustomModel(repoID: repo, displayName: nil, recipe: recipe)
        }

        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(l10n.computePopModelTitle)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))

                Spacer(minLength: 4)

                if recipe != .notebook {
                    ComputeCompactHeaderPillButton(
                        title: l10n.computePopModelAddCustomAction,
                        systemImage: isAddCustomExpanded ? "chevron.up" : "plus",
                        isActive: isAddCustomExpanded,
                        isDark: isDark,
                        accent: accentColor
                    ) {
                        withAnimation(HimalayaMotion.fast(reduceMotion: reduceMotion)) {
                            isAddCustomExpanded.toggle()
                            showCustomRepoValidationError = false
                            if isAddCustomExpanded && customRepoDraft.isEmpty && isValidCustomQuery {
                                customRepoDraft = query
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 4)

            if isAddCustomExpanded && recipe != .notebook {
                VStack(alignment: .leading, spacing: 6) {
                    TextField(l10n.computePopModelRepoPlaceholder, text: $customRepoDraft)
                        .himalayaInputChrome(isError: showCustomRepoValidationError)
                        .accessibilityLabel(l10n.computePopModelRepoPlaceholder)
                        .onChange(of: customRepoDraft) { _, _ in
                            if showCustomRepoValidationError {
                                showCustomRepoValidationError = false
                            }
                        }
                        .onSubmit {
                            submitCustomModelDraft(recipe: recipe)
                        }

                    TextField(l10n.computePopModelAliasPlaceholder, text: $customAliasDraft)
                        .himalayaInputChrome()
                        .accessibilityLabel(l10n.computePopModelAliasPlaceholder)
                        .onSubmit {
                            submitCustomModelDraft(recipe: recipe)
                        }

                    if showCustomRepoValidationError {
                        Text(l10n.computePopModelInvalidRepoHint)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(HimalayaColor.statusRed(isDark))
                            .padding(.horizontal, 2)
                    }

                    HimalayaPrimaryButton(
                        l10n.computePopModelAddAndUse,
                        systemImage: "plus.circle.fill",
                        fullWidth: true
                    ) {
                        submitCustomModelDraft(recipe: recipe)
                    }
                }
                .padding(8)
                .background(
                    HimalayaColor.segmentedTrack(isDark).opacity(isDark ? 0.50 : 0.45),
                    in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                )
            }

            if recipe != .notebook {
                TextField(l10n.computePopModelSearchPlaceholder, text: $searchText)
                    .himalayaInputChrome()
                    .accessibilityLabel(l10n.computePopModelSearchPlaceholder)
                    .onSubmit {
                        if isValidCustomQuery {
                            applyCustomRepo(query)
                            searchText = ""
                        } else if (favoriteItems.count + nonFavoriteCustomItems.count + nonFavoriteBuiltInItems.count) == 1,
                                  let onlyMatch = (favoriteItems + nonFavoriteCustomItems + nonFavoriteBuiltInItems).first
                        {
                            onSelectItem(onlyMatch)
                        } else if !hasAnyLocalMatch,
                                  viewModel.hfSearchResults.count == 1,
                                  let onlyHFMatch = viewModel.hfSearchResults.first
                        {
                            applyCustomRepo(onlyHFMatch.repoID)
                        }
                    }
            }

            // Show active custom repo notice only if it's somehow not in savedCustoms yet (legacy draft)
            if let activeCustomRepo,
               !activeCustomRepo.isEmpty,
               !savedCustoms.contains(where: { $0.repoID == activeCustomRepo })
            {
                HStack(spacing: 6) {
                    HimalayaIcon("checkmark.circle.fill", size: 11)
                        .foregroundStyle(accentColor)
                        .accessibilityHidden(true)
                    Text("\(l10n.computePopModelCurrentCustom): \(activeCustomRepo)")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 4)
                    ComputeRowMiniIconButton(
                        systemImage: "star",
                        helpText: l10n.computePopModelSaveFavoriteHelp,
                        tint: HimalayaColor.textTertiary(isDark),
                        isDark: isDark
                    ) {
                        toggleFavoriteHFResult(activeCustomRepo)
                    }
                }
                .padding(.horizontal, 6)
            }

            HimalayaScrollView(.vertical, indicators: .overlay) {
                VStack(alignment: .leading, spacing: 8) {
                    if !favoriteItems.isEmpty {
                        modelSectionBlock(
                            title: l10n.computePopModelSectionFavorites,
                            items: favoriteItems,
                            isDark: isDark,
                            accent: accentColor,
                            onSelect: onSelectItem,
                            onToggleFavorite: onToggleFavorite,
                            onDeleteCustom: onDeleteCustom
                        )
                    }

                    if !nonFavoriteCustomItems.isEmpty {
                        modelSectionBlock(
                            title: l10n.computePopModelSectionCustom,
                            items: nonFavoriteCustomItems,
                            isDark: isDark,
                            accent: accentColor,
                            onSelect: onSelectItem,
                            onToggleFavorite: onToggleFavorite,
                            onDeleteCustom: onDeleteCustom
                        )
                    }

                    if !nonFavoriteBuiltInItems.isEmpty {
                        modelSectionBlock(
                            title: (!favoriteItems.isEmpty || !nonFavoriteCustomItems.isEmpty)
                                ? l10n.computePopModelSectionRecommended
                                : nil,
                            items: nonFavoriteBuiltInItems,
                            isDark: isDark,
                            accent: accentColor,
                            onSelect: onSelectItem,
                            onToggleFavorite: onToggleFavorite,
                            onDeleteCustom: onDeleteCustom
                        )
                    }

                    if isValidCustomQuery && !queryAlreadySaved {
                        HimalayaSecondaryButton(
                            l10n.computePopModelAddAndUse,
                            systemImage: "plus.circle",
                            fullWidth: true
                        ) {
                            applyCustomRepo(query)
                            searchText = ""
                        }
                        .keyboardShortcut(.defaultAction)
                    } else if recipe == .llm && query.count >= 2 && !isValidCustomQuery {
                        VStack(alignment: .leading, spacing: 6) {
                            if hasAnyLocalMatch {
                                HimalayaRowDivider()
                            }
                            HStack(spacing: 6) {
                                Text(l10n.computePopModelLiveHFSectionTitle)
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                                if viewModel.isSearchingHFModels {
                                    LeadingIndicatorSlot(
                                        idleContent: .none,
                                        isLoading: true,
                                        isConfirmed: false,
                                        checkmarkColor: HimalayaColor.statusGreen(isDark),
                                        spinnerTint: accentColor
                                    )
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 4)

                            if !viewModel.hfSearchResults.isEmpty {
                                let hfResults = viewModel.hfSearchResults
                                let favoriteHFRepoIDs = Set(
                                    hfResults
                                        .map(\.repoID)
                                        .filter { viewModel.isFavoriteCustomModel(repoID: $0, recipe: recipe) }
                                )
                                let unfavHelpLabel = l10n.computePopModelUnfavoriteHelp
                                let saveFavHelpLabel = l10n.computePopModelSaveFavoriteHelp
                                VStack(alignment: .leading, spacing: 2) {
                                    ForEach(hfResults) { @Sendable item in
                                        let isFav = favoriteHFRepoIDs.contains(item.repoID)
                                        ComputeHFSearchResultRow(
                                            item: item,
                                            isSelected: activeCustomRepo == item.repoID,
                                            isFavorite: isFav,
                                            tokenBadge: item.isGated ? tokenBadgeLabel : nil,
                                            downloadsLabel: Self.formatCompactDownloads(item.downloads),
                                            favoriteHelp: isFav ? unfavHelpLabel : saveFavHelpLabel,
                                            isDark: isDark,
                                            accent: accentColor,
                                            onSelect: {
                                                applyCustomRepo(item.repoID)
                                            },
                                            onToggleFavorite: {
                                                toggleFavoriteHFResult(item.repoID)
                                            }
                                        )
                                    }
                                }
                            } else if viewModel.isSearchingHFModels {
                                Text(l10n.computePopModelSearchingHF)
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                                    .padding(.horizontal, 4)
                            } else {
                                if let searchError = viewModel.hfSearchError {
                                    Text(searchError)
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(HimalayaColor.statusAmber(isDark))
                                        .fixedSize(horizontal: false, vertical: true)
                                        .padding(.horizontal, 4)
                                } else if !hasAnyLocalMatch {
                                    Text(l10n.computePopModelCustomGuide)
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                                        .fixedSize(horizontal: false, vertical: true)
                                        .padding(.horizontal, 4)
                                } else {
                                    Text(l10n.computePopModelHFSearchNoResults)
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(HimalayaColor.textTertiary(isDark))
                                        .padding(.horizontal, 4)
                                }

                                HimalayaSecondaryButton(
                                    l10n.computePopModelSearchOnHF,
                                    systemImage: "arrow.up.right.square",
                                    fullWidth: true
                                ) {
                                    if let url = huggingFaceGGUFSearchURL(query: query) {
                                        NSWorkspace.shared.open(url)
                                    }
                                }
                            }
                        }
                    } else if !query.isEmpty && !hasAnyLocalMatch && recipe != .notebook {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(l10n.computePopModelCustomGuide)
                                .font(.system(size: 11.5))
                                .foregroundStyle(HimalayaColor.textSecondary(isDark))
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.horizontal, 4)

                            HimalayaSecondaryButton(
                                l10n.computePopModelSearchOnHF,
                                systemImage: "arrow.up.right.square",
                                fullWidth: true
                            ) {
                                if let url = huggingFaceGGUFSearchURL(query: query) {
                                    NSWorkspace.shared.open(url)
                                }
                            }
                        }
                    }
                }
            }
            .frame(maxHeight: 280)

            if recipe == .llm {
                HimalayaRowDivider()
                let quantOptions: [HimalayaSegmentedOption<QuantizationPreset>] = [
                    HimalayaSegmentedOption(.auto, title: l10n.computePopQuantAuto),
                    HimalayaSegmentedOption(.q8_0, title: "Q8_0"),
                    HimalayaSegmentedOption(.q6_K, title: "Q6_K"),
                    HimalayaSegmentedOption(.q4_K_M, title: "Q4_K_M")
                ]
                HimalayaSegmentedControl(
                    options: quantOptions,
                    selection: $localQuantization
                )
                .disabled(viewModel.pipelineMachine.isBusy)

                if let breakdown = viewModel.currentVRAMEstimate.breakdown {
                    let req = String(format: "%.1f", breakdown.requiredGB)
                    let cap = String(format: "%.0f", breakdown.capacityGB)
                    Text("\(req) / \(cap) GB")
                        .font(.system(size: 11.5, weight: breakdown.fits ? .regular : .semibold))
                        .monospacedDigit()
                        .foregroundStyle(breakdown.fits ? HimalayaColor.textTertiary(isDark) : HimalayaColor.statusRed(isDark))
                        .padding(.horizontal, 4)
                } else {
                    Text(l10n.computeVRAMUnknownLegend)
                        .font(.system(size: 11.5))
                        .foregroundStyle(HimalayaColor.statusAmber(isDark))
                        .padding(.horizontal, 4)
                }
            }
        }
        .padding(10)
        .frame(width: 360)
        .onAppear {
            localQuantization = viewModel.draftConfig.quantization
            viewModel.prefetchMissingCustomModelMetadata(for: viewModel.draftConfig.recipe)
        }
        .onDisappear {
            viewModel.clearHFModelSearch()
        }
        .onChange(of: searchText) { _, next in
            if viewModel.draftConfig.recipe == .llm {
                let trimmed = next.trimmingCharacters(in: .whitespacesAndNewlines)
                if ComputeCustomModelEntry.normalizedRepoID(trimmed) != nil {
                    viewModel.clearHFModelSearch()
                } else {
                    viewModel.updateHFModelSearchQuery(trimmed)
                }
            }
        }
        .onChange(of: viewModel.draftConfig.quantization) { _, external in
            if localQuantization != external {
                localQuantization = external
            }
        }
        .onChange(of: localQuantization) { _, next in
            guard next != viewModel.draftConfig.quantization else { return }
            viewModel.selectQuantization(next)
            if localQuantization != viewModel.draftConfig.quantization {
                localQuantization = viewModel.draftConfig.quantization
            }
        }
    }

    @ViewBuilder
    private func modelSectionBlock(
        title: String?,
        items: [ComputeModelPopoverRowItem],
        isDark: Bool,
        accent: Color,
        onSelect: @escaping @MainActor @Sendable (ComputeModelPopoverRowItem) -> Void,
        onToggleFavorite: @escaping @MainActor @Sendable (ComputeModelPopoverRowItem) -> Void,
        onDeleteCustom: @escaping @MainActor @Sendable (ComputeCustomModelEntry) -> Void
    ) -> some View {
        let favHelp = l10n.computePopModelFavoriteHelp
        let unfavHelp = l10n.computePopModelUnfavoriteHelp
        let deleteHelp = l10n.computePopModelDeleteCustomHelp
        let showStar = viewModel.draftConfig.recipe != .notebook

        VStack(alignment: .leading, spacing: 3) {
            if let title {
                Text(title)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    .padding(.horizontal, 6)
            }
            ForEach(items) { @Sendable item in
                let deleteAction: (@MainActor @Sendable () -> Void)? = {
                    if case .custom(let entry) = item.kind {
                        return { @MainActor @Sendable in onDeleteCustom(entry) }
                    }
                    return nil
                }()
                ComputeModelOptionRow(
                    title: item.title,
                    subtitle: item.subtitle,
                    tokenBadge: item.tokenBadge,
                    isSelected: item.isSelected,
                    isFavorite: item.isFavorite,
                    showsFavoriteButton: showStar,
                    canDelete: deleteAction != nil,
                    favoriteHelpText: item.isFavorite ? unfavHelp : favHelp,
                    deleteHelpText: deleteHelp,
                    isDark: isDark,
                    accent: accent,
                    onSelect: { @MainActor @Sendable in onSelect(item) },
                    onToggleFavorite: { @MainActor @Sendable in onToggleFavorite(item) },
                    onDelete: deleteAction
                )
            }
        }
    }

    private func submitCustomModelDraft(recipe: ComputeRecipe) {
        let trimmedRepo = customRepoDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard ComputeCustomModelEntry.normalizedRepoID(trimmedRepo) != nil else {
            showCustomRepoValidationError = true
            return
        }
        let alias = customAliasDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        _ = viewModel.addCustomModel(
            repoID: trimmedRepo,
            displayName: alias.isEmpty ? nil : alias,
            recipe: recipe,
            selectImmediately: true
        )
        customRepoDraft = ""
        customAliasDraft = ""
        showCustomRepoValidationError = false
        withAnimation(HimalayaMotion.fast(reduceMotion: reduceMotion)) {
            isAddCustomExpanded = false
        }
        if recipe != .llm {
            viewModel.sendUXEvent(.closePopover)
        }
    }

    nonisolated private static func formatCompactDownloads(_ count: Int) -> String {
        if count >= 1_000_000 {
            return String(format: "%.1fM", Double(count) / 1_000_000.0)
        }
        if count >= 1_000 {
            return String(format: "%.1fk", Double(count) / 1_000.0)
        }
        return "\(max(0, count))"
    }

    private func huggingFaceGGUFSearchURL(query: String) -> URL? {
        var components = URLComponents(string: "https://huggingface.co/models")
        var items = [
            URLQueryItem(name: "library", value: "gguf"),
            URLQueryItem(name: "sort", value: "trending")
        ]
        if !query.isEmpty {
            items.append(URLQueryItem(name: "search", value: query))
        }
        components?.queryItems = items
        return components?.url
    }
}

private struct ComputeCompactHeaderPillButton: View {
    let title: String
    let systemImage: String
    let isActive: Bool
    let isDark: Bool
    let accent: Color
    let action: @MainActor @Sendable () -> Void

    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        Button(action: action) {
            HStack(spacing: 4) {
                HimalayaIcon(systemImage, size: 10)
                    .accessibilityHidden(true)
                Text(title)
                    .font(.system(size: 11.5, weight: .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(isActive ? accent : HimalayaColor.textSecondary(isDark))
            .padding(.horizontal, 8)
            .frame(height: 24)
            .background(
                isActive
                    ? accent.opacity(isDark ? 0.18 : 0.12)
                    : (isHovered ? HimalayaColor.hoverNeutral(isDark) : Color.clear),
                in: shape
            )
            .overlay(
                ZStack {
                    shape.strokeBorder(
                        isActive ? accent.opacity(0.35) : HimalayaColor.borderSubtle(isDark),
                        lineWidth: 1
                    )
                    HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused)
                }
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .focused($isFocused)
        .help(title)
        .accessibilityLabel(title)
        .onHover { isHovered = $0 }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }
}

private struct ComputeRowMiniIconButton: View {
    let systemImage: String
    let helpText: String
    let tint: Color
    let isDark: Bool
    let action: @MainActor @Sendable () -> Void

    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        Button(action: action) {
            HimalayaIcon(systemImage, size: 12)
                .foregroundStyle(tint)
                .frame(width: 24, height: 24)
                .background(isHovered ? HimalayaColor.hoverNeutral(isDark) : Color.clear, in: shape)
                .overlay(HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .focused($isFocused)
        .help(helpText)
        .accessibilityLabel(helpText)
        .onHover { isHovered = $0 }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }
}

private struct ComputeHFSearchResultRow: View {
    let item: ComputeHFModelSearchItem
    let isSelected: Bool
    let isFavorite: Bool
    let tokenBadge: String?
    let downloadsLabel: String
    let favoriteHelp: String
    let isDark: Bool
    let accent: Color
    let onSelect: @MainActor @Sendable () -> Void
    let onToggleFavorite: @MainActor @Sendable () -> Void

    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    nonisolated init(
        item: ComputeHFModelSearchItem,
        isSelected: Bool,
        isFavorite: Bool,
        tokenBadge: String?,
        downloadsLabel: String,
        favoriteHelp: String,
        isDark: Bool,
        accent: Color,
        onSelect: @escaping @MainActor @Sendable () -> Void,
        onToggleFavorite: @escaping @MainActor @Sendable () -> Void
    ) {
        self.item = item
        self.isSelected = isSelected
        self.isFavorite = isFavorite
        self.tokenBadge = tokenBadge
        self.downloadsLabel = downloadsLabel
        self.favoriteHelp = favoriteHelp
        self.isDark = isDark
        self.accent = accent
        self.onSelect = onSelect
        self.onToggleFavorite = onToggleFavorite
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        HStack(spacing: 4) {
            Button(action: onSelect) {
                HStack(spacing: 6) {
                    HimalayaIcon("checkmark", size: 11)
                        .foregroundStyle(accent)
                        .opacity(isSelected ? 1 : 0)
                        .frame(width: 14)
                        .accessibilityHidden(true)

                    Text(item.repoID)
                        .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                        .foregroundStyle(HimalayaColor.textPrimary(isDark))
                        .lineLimit(1)
                        .truncationMode(.middle)

                    Spacer(minLength: 4)

                    if let tokenBadge {
                        Text(tokenBadge)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(HimalayaColor.statusAmber(isDark))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(HimalayaColor.statusAmber(isDark).opacity(0.14), in: Capsule())
                    }

                    Text(downloadsLabel)
                        .font(.system(size: 11))
                        .monospacedDigit()
                        .foregroundStyle(HimalayaColor.textTertiary(isDark))
                }
                .padding(.leading, 8)
                .padding(.trailing, 4)
                .frame(minHeight: 32)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .focused($isFocused)
            .onChange(of: isFocused) { _, focused in
                isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
            }

            ComputeRowMiniIconButton(
                systemImage: isFavorite ? "star.fill" : "star",
                helpText: favoriteHelp,
                tint: isFavorite ? HimalayaColor.statusAmber(isDark) : HimalayaColor.textTertiary(isDark),
                isDark: isDark,
                action: onToggleFavorite
            )
            .padding(.trailing, 4)
        }
        .background(
            (isHovered || isSelected) ? HimalayaColor.selectedNeutral(isDark) : Color.clear,
            in: shape
        )
        .overlay(HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused))
        .onHover { isHovered = $0 }
    }
}

private struct ComputeModelOptionRow: View {
    let title: String
    let subtitle: String?
    let tokenBadge: String?
    let isSelected: Bool
    let isFavorite: Bool
    let showsFavoriteButton: Bool
    let canDelete: Bool
    let favoriteHelpText: String
    let deleteHelpText: String
    let isDark: Bool
    let accent: Color
    let onSelect: @MainActor @Sendable () -> Void
    let onToggleFavorite: @MainActor @Sendable () -> Void
    let onDelete: (@MainActor @Sendable () -> Void)?

    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    nonisolated init(
        title: String,
        subtitle: String?,
        tokenBadge: String?,
        isSelected: Bool,
        isFavorite: Bool,
        showsFavoriteButton: Bool,
        canDelete: Bool,
        favoriteHelpText: String,
        deleteHelpText: String,
        isDark: Bool,
        accent: Color,
        onSelect: @escaping @MainActor @Sendable () -> Void,
        onToggleFavorite: @escaping @MainActor @Sendable () -> Void,
        onDelete: (@MainActor @Sendable () -> Void)?
    ) {
        self.title = title
        self.subtitle = subtitle
        self.tokenBadge = tokenBadge
        self.isSelected = isSelected
        self.isFavorite = isFavorite
        self.showsFavoriteButton = showsFavoriteButton
        self.canDelete = canDelete
        self.favoriteHelpText = favoriteHelpText
        self.deleteHelpText = deleteHelpText
        self.isDark = isDark
        self.accent = accent
        self.onSelect = onSelect
        self.onToggleFavorite = onToggleFavorite
        self.onDelete = onDelete
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        HStack(spacing: 4) {
            Button(action: onSelect) {
                HStack(spacing: 8) {
                    HimalayaIcon("checkmark", size: 11)
                        .foregroundStyle(accent)
                        .opacity(isSelected ? 1 : 0)
                        .frame(width: 14)
                        .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 1) {
                        Text(title)
                            .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                            .foregroundStyle(HimalayaColor.textPrimary(isDark))
                            .lineLimit(1)
                            .truncationMode(.middle)

                        if let subtitle, !subtitle.isEmpty {
                            Text(subtitle)
                                .font(.system(size: 11))
                                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }

                    Spacer(minLength: 4)

                    if let tokenBadge {
                        Text(tokenBadge)
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(HimalayaColor.statusAmber(isDark))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(HimalayaColor.statusAmber(isDark).opacity(0.14), in: Capsule())
                    }
                }
                .padding(.leading, 8)
                .padding(.trailing, 4)
                .padding(.vertical, subtitle == nil ? 0 : 4)
                .frame(minHeight: 34)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .focused($isFocused)
            .onChange(of: isFocused) { _, focused in
                isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
            }

            if showsFavoriteButton {
                ComputeRowMiniIconButton(
                    systemImage: isFavorite ? "star.fill" : "star",
                    helpText: favoriteHelpText,
                    tint: isFavorite ? HimalayaColor.statusAmber(isDark) : HimalayaColor.textTertiary(isDark),
                    isDark: isDark,
                    action: onToggleFavorite
                )
            }

            if canDelete, let onDelete {
                ComputeRowMiniIconButton(
                    systemImage: "trash",
                    helpText: deleteHelpText,
                    tint: HimalayaColor.textTertiary(isDark),
                    isDark: isDark,
                    action: onDelete
                )
            }
        }
        .padding(.trailing, (showsFavoriteButton || canDelete) ? 4 : 0)
        .background(
            (isHovered || isSelected) ? HimalayaColor.selectedNeutral(isDark) : Color.clear,
            in: shape
        )
        .overlay(HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused))
        .onHover { isHovered = $0 }
    }
}

// MARK: - 4. Port & Public Cloudflare Exposure Popover

private struct ComputePortPopoverView: View {
    @Bindable var viewModel: ComputeViewModel
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme
    @State private var localPortText: String = ""
    @State private var localCloudflareEnabled: Bool = true
    @State private var localCloudflareMinutes: Int = ComputeGuardsConfig.sessionLifetimeCloudflareMinutes

    var body: some View {
        let isDark = colorScheme == .dark
        let portError = viewModel.portDraftValidationError ?? viewModel.draftConfig.portValidationError
        let durationOptions: [HimalayaSegmentedOption<Int>] = [
            HimalayaSegmentedOption(
                ComputeGuardsConfig.sessionLifetimeCloudflareMinutes,
                title: l10n.computeCloudflareDurationSessionLifetimeShort
            ),
            HimalayaSegmentedOption(30, title: "30m"),
            HimalayaSegmentedOption(60, title: "60m"),
            HimalayaSegmentedOption(120, title: "120m")
        ]

        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(l10n.computePopPortTitle)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                Spacer()
                HimalayaHelpPopoverTrigger(
                    accessibilityLabel: l10n.computePopPortTitle,
                    helpText: l10n.computePopPortTitle,
                    arrowEdge: .trailing
                ) {
                    Text(l10n.computePopPortExplain)
                        .font(.system(size: 12))
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(width: 240, alignment: .leading)
                        .padding(12)
                        .onHover { hovering in
                            if hovering {
                                viewModel.sendUXEvent(.pointerEnteredPopoverOrAnchor(.port))
                            }
                        }
                }
            }
            .padding(.horizontal, 4)

            TextField(l10n.computePopPortPlaceholder, text: $localPortText)
                .font(.system(size: 12.5, design: .monospaced))
                .monospacedDigit()
                .himalayaInputChrome(isError: portError != nil)
                .accessibilityLabel(l10n.computePopPortTitle)
                .disabled(viewModel.pipelineMachine.isBusy)
                .onAppear {
                    if localPortText != viewModel.portInputDraft {
                        localPortText = viewModel.portInputDraft
                    }
                }
                .onChange(of: viewModel.portInputDraft) { _, external in
                    if localPortText != external {
                        localPortText = external
                    }
                }
                .onChange(of: localPortText) { _, next in
                    guard next != viewModel.portInputDraft else { return }
                    viewModel.updatePortInputDraft(next)
                    if localPortText != viewModel.portInputDraft {
                        localPortText = viewModel.portInputDraft
                    }
                }
                .onSubmit {
                    viewModel.commitPortDraft()
                }

            if let portError {
                Text(portError == .reservedByColab8080 ? l10n.computeBlockPort8080 : l10n.computeBlockPortRange)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(HimalayaColor.statusRed(isDark))
                    .padding(.horizontal, 4)
            } else {
                Text("http://127.0.0.1:\(viewModel.draftConfig.localPort)\(viewModel.draftConfig.recipe.defaultEndpointPath)")
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    .padding(.horizontal, 4)
            }

            HimalayaRowDivider()

            HStack(spacing: 8) {
                Text(l10n.computePopPublicToggle)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                Spacer()
                Toggle(
                    l10n.computePopPublicToggle,
                    isOn: $localCloudflareEnabled
                )
                .labelsHidden()
                .toggleStyle(HimalayaSwitchToggleStyle())
                .disabled(viewModel.pipelineMachine.isBusy)
            }
            .padding(.horizontal, 4)

            if viewModel.draftConfig.enableCloudflareTunnel {
                VStack(alignment: .leading, spacing: 5) {
                    Text(l10n.computePopPublicDuration)
                        .font(.system(size: 11.5))
                        .foregroundStyle(HimalayaColor.textTertiary(isDark))
                        .padding(.horizontal, 4)
                    HimalayaSegmentedControl(
                        options: durationOptions,
                        selection: $localCloudflareMinutes
                    )
                    .disabled(viewModel.pipelineMachine.isBusy)
                    Text(
                        viewModel.draftConfig.isCloudflareSessionLifetime
                            ? l10n.computeCloudflareDurationSessionLifetimeNote
                            : l10n.computeCloudflareDurationTimedNote
                    )
                    .font(.system(size: 11))
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 4)
                }
            }
        }
        .padding(10)
        .frame(width: 280)
        .onAppear {
            localCloudflareEnabled = viewModel.draftConfig.enableCloudflareTunnel
            localCloudflareMinutes = viewModel.draftConfig.cloudflareExposureMinutes
        }
        .onChange(of: viewModel.draftConfig.enableCloudflareTunnel) { _, external in
            if localCloudflareEnabled != external {
                localCloudflareEnabled = external
            }
        }
        .onChange(of: localCloudflareEnabled) { _, next in
            guard next != viewModel.draftConfig.enableCloudflareTunnel else { return }
            viewModel.setCloudflareEnabled(next)
            if localCloudflareEnabled != viewModel.draftConfig.enableCloudflareTunnel {
                localCloudflareEnabled = viewModel.draftConfig.enableCloudflareTunnel
            }
        }
        .onChange(of: viewModel.draftConfig.cloudflareExposureMinutes) { _, external in
            if localCloudflareMinutes != external {
                localCloudflareMinutes = external
            }
        }
        .onChange(of: localCloudflareMinutes) { _, next in
            guard next != viewModel.draftConfig.cloudflareExposureMinutes else { return }
            viewModel.setCloudflareExposureMinutes(next)
            if localCloudflareMinutes != viewModel.draftConfig.cloudflareExposureMinutes {
                localCloudflareMinutes = viewModel.draftConfig.cloudflareExposureMinutes
            }
        }
    }
}

// MARK: - 5. Idle Timeout Popover

private struct ComputeIdlePopoverView: View {
    @Bindable var viewModel: ComputeViewModel
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme

    private let choices = [15, 30, 60]

    var body: some View {
        let isDark = colorScheme == .dark
        let accentColor = theme.accent
        let selected = viewModel.draftConfig.idleShutdownMinutes
        let idleOptions: [ComputeIdleChoiceItem] = choices.map { minutes in
            ComputeIdleChoiceItem(minutes: minutes, label: l10n.computeTokenIdleMinutes(minutes))
        }
        let onSelectIdle: @MainActor @Sendable (Int) -> Void = { [viewModel] minutes in
            viewModel.setIdleShutdownMinutes(minutes)
            viewModel.sendUXEvent(.closePopover)
        }

        VStack(alignment: .leading, spacing: 6) {
            Text(l10n.computePopIdleTitle)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                .padding(.horizontal, 6)

            ForEach(idleOptions) { @Sendable item in
                ComputeSimpleChoiceRow(
                    label: item.label,
                    isSelected: selected == item.minutes,
                    isDark: isDark,
                    accent: accentColor
                ) {
                    onSelectIdle(item.minutes)
                }
            }
        }
        .padding(10)
        .frame(width: 280)
    }
}

// MARK: - 6. Shutdown Action Popover

private struct ComputeShutdownPopoverView: View {
    @Bindable var viewModel: ComputeViewModel
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme

    var body: some View {
        let isDark = colorScheme == .dark
        let saveLabel = viewModel.draftConfig.recipe == .comfyui
            ? l10n.computeTokenSaveWorksAndStop
            : l10n.computeTokenSaveAndStop

        VStack(alignment: .leading, spacing: 6) {
            Text(l10n.computePopShutdownTitle)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                .padding(.horizontal, 6)

            if viewModel.draftConfig.mountDrive {
                ComputeSimpleChoiceRow(
                    label: saveLabel,
                    isSelected: viewModel.draftConfig.saveBeforeShutdown,
                    isDark: isDark,
                    accent: theme.accent
                ) {
                    viewModel.setSaveBeforeShutdown(true)
                    viewModel.sendUXEvent(.closePopover)
                }
            } else {
                Text(l10n.computePopShutdownNeedsDrive)
                    .font(.system(size: 11.5))
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    .padding(.horizontal, 6)
            }

            ComputeSimpleChoiceRow(
                label: l10n.computeTokenStopDirect,
                isSelected: !viewModel.draftConfig.effectiveSaveBeforeShutdown,
                isDark: isDark,
                accent: theme.accent
            ) {
                viewModel.setSaveBeforeShutdown(false)
                viewModel.sendUXEvent(.closePopover)
            }
        }
        .padding(10)
        .frame(width: 280)
    }
}

// MARK: - 7. Running Connection Health Detail Popover

private struct ComputeConnectionHealthPopoverView: View {
    @Bindable var viewModel: ComputeViewModel
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark
        let endpoint = viewModel.pipelineMachine.activeEndpoint ?? "—"
        let driveMounted = viewModel.driveConsentMachine.state == .mounted
        let heartbeatValue: String = switch viewModel.kernelHeartbeatPhase {
        case .idle:
            l10n.computeKernelHeartbeatPending
        case .active(let lastBeat, let count):
            if let lastBeat, count > 0 {
                "\(ComputeViewModel.formatClockHHMM(lastBeat)) · #\(count)"
            } else {
                l10n.computeKernelHeartbeatPending
            }
        case .degraded:
            l10n.computeKernelHeartbeatDegraded
        }
        let supportsArtifactSync = viewModel.supportsArtifactSyncForActiveRecipe
        let syncStatusValue: String = {
            if !viewModel.artifactSyncConfig.enabled {
                return l10n.computeArtifactSyncDisabledShort
            }
            if viewModel.artifactSyncPhase == .syncing {
                return l10n.computeArtifactSyncSyncingShort
            }
            if viewModel.sessionSyncedArtifactsCount > 0 {
                let bytesText = ByteCountFormatter.string(
                    fromByteCount: viewModel.sessionSyncedArtifactsBytes,
                    countStyle: .file
                )
                return l10n.computeArtifactSyncSyncedCount(
                    viewModel.sessionSyncedArtifactsCount,
                    sizeText: bytesText
                )
            }
            if case .failed = viewModel.artifactSyncPhase {
                return l10n.computeKernelHeartbeatDegraded
            }
            return l10n.computeArtifactSyncWaitingShort
        }()

        let sshStatusLabel: String = switch viewModel.tunnelMachine.state.sshPhase {
        case .connected: l10n.computeChannelConnectedShort
        case .connecting: l10n.computeChannelConnectingShort
        case .reconnecting(let attempt): l10n.computeChannelSSHReconnectingShort(attempt)
        case .failed: l10n.computeChannelFailedShort
        case .disabled: l10n.computeChannelOfflineShort
        }
        let cfStatusLabel: String = switch viewModel.tunnelMachine.state.cloudflarePhase {
        case .active:
            (viewModel.activePublicExposure?.isSessionLifetime ?? true)
                ? l10n.computeChannelCloudflareSessionBadge
                : l10n.computeChannelActiveShort
        case .starting: l10n.computeChannelStartingShort
        case .failed: l10n.computeChannelFailedShort
        case .expired: l10n.computeChannelExpiredShort
        case .disabled: l10n.computeChannelDisabledShort
        }

        VStack(alignment: .leading, spacing: 8) {
            Text(l10n.computeHealthHealthy)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(HimalayaColor.textPrimary(isDark))

            VStack(alignment: .leading, spacing: 4) {
                healthMetaRow(label: "Endpoint", value: endpoint, isDark: isDark)
                healthMetaRow(
                    label: l10n.computeChannelSSHLabel,
                    value: sshStatusLabel,
                    isDark: isDark
                )
                healthMetaRow(
                    label: l10n.computeChannelCloudflareLabel,
                    value: cfStatusLabel,
                    isDark: isDark
                )
                healthMetaRow(
                    label: "Google Drive",
                    value: driveMounted ? l10n.computeCheckPassed : l10n.computeTokenNoDrive,
                    isDark: isDark
                )
                healthMetaRow(
                    label: l10n.computeKernelHeartbeatLabel,
                    value: heartbeatValue,
                    isDark: isDark
                )
                if supportsArtifactSync {
                    healthMetaRow(
                        label: l10n.computeArtifactSyncRowLabel,
                        value: syncStatusValue,
                        isDark: isDark
                    )
                }
            }

            HimalayaRowDivider()

            if supportsArtifactSync {
                HStack(spacing: 8) {
                    HimalayaSecondaryButton(
                        l10n.computeArtifactSyncNowAction,
                        systemImage: "arrow.down.circle",
                        isLoading: viewModel.artifactSyncPhase == .syncing,
                        isDisabled: viewModel.artifactSyncPhase == .syncing,
                        fullWidth: true
                    ) {
                        viewModel.triggerManualArtifactSync()
                    }
                    HimalayaIconButton(
                        systemImage: "folder",
                        helpText: l10n.computeArtifactSyncOpenFolderAction
                    ) {
                        viewModel.openLocalArtifactDirectory()
                        viewModel.sendUXEvent(.closePopover)
                    }
                }
            }

            HimalayaSecondaryButton(l10n.computeChannelRetrySSHAction, systemImage: "arrow.triangle.2.circlepath", fullWidth: true) {
                viewModel.retrySSHChannel()
                viewModel.sendUXEvent(.closePopover)
            }

            HimalayaSecondaryButton(
                viewModel.tunnelMachine.isCloudflareActive
                    ? l10n.computeChannelRestartAction + " Cloudflare"
                    : l10n.computeChannelEnableCloudflareAction,
                systemImage: "cloud",
                fullWidth: true
            ) {
                viewModel.retryOrEnableCloudflareChannel()
                viewModel.sendUXEvent(.closePopover)
            }
        }
        .padding(12)
        .frame(width: 280)
    }

    private func healthMetaRow(label: String, value: String, isDark: Bool) -> some View {
        HStack {
            Text(label)
                .font(.system(size: 11.5))
                .foregroundStyle(HimalayaColor.textTertiary(isDark))
            Spacer()
            Text(value)
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(HimalayaColor.textPrimary(isDark))
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }
}

// MARK: - 8. Running Local Coding Agents Popover

private struct ComputeCodingAgentRowModel: Identifiable, Sendable {
    let agent: CodingAgentKind
    let isInstalled: Bool
    let isEnabled: Bool
    let phase: CodingAgentBindingPhase
    let statusLabel: String
    var id: CodingAgentKind { agent }
}

private struct ComputeCodingAgentsPopoverView: View {
    @Bindable var viewModel: ComputeViewModel
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme

    var body: some View {
        let isDark = colorScheme == .dark
        let accentColor = theme.accent
        let isBusy = viewModel.codingAgentActionPhase == .importing || viewModel.codingAgentActionPhase == .cleaning
        let isCodexCopied = viewModel.codingAgentActionPhase == .copiedCodexCommand
        let rowModels: [ComputeCodingAgentRowModel] = CodingAgentKind.allCases.map { agent in
            let state = viewModel.codingAgentStatuses[agent]
            let isInstalled = state?.isInstalled == true
            let phase = state?.phase ?? (isInstalled ? .readyToImport : .notInstalled)
            return ComputeCodingAgentRowModel(
                agent: agent,
                isInstalled: isInstalled,
                isEnabled: viewModel.agentPreferences.enabledAgents.contains(agent),
                phase: phase,
                statusLabel: statusText(for: phase, isInstalled: isInstalled)
            )
        }
        let onToggle: @MainActor @Sendable (CodingAgentKind) -> Void = { [viewModel] agent in
            viewModel.toggleCodingAgentEnabled(agent)
        }
        let canImport = !isBusy && !viewModel.installedCodingAgents.isEmpty && viewModel.activeCodingAgentDescriptor != nil
        let canCleanup = !isBusy && (!viewModel.importedCodingAgents.isEmpty || !viewModel.staleCodingAgents.isEmpty)
        let showCodexHint = viewModel.codingAgentStatuses[.codex]?.isInstalled == true
            || viewModel.codingAgentStatuses[.codex]?.phase == .imported

        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(l10n.computeAgentsPopoverTitle)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                Spacer()
                HimalayaHelpPopoverTrigger(
                    accessibilityLabel: l10n.computeAgentsSectionTitle,
                    helpText: l10n.computeAgentsSectionTitle,
                    arrowEdge: .trailing
                ) {
                    Text(l10n.computeAgentsHelpText)
                        .font(.system(size: 12))
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(width: 240, alignment: .leading)
                        .padding(12)
                        .onHover { hovering in
                            if hovering {
                                viewModel.sendUXEvent(.pointerEnteredPopoverOrAnchor(.codingAgents))
                            }
                        }
                }
            }
            .padding(.horizontal, 4)

            VStack(alignment: .leading, spacing: 2) {
                ForEach(rowModels) { @Sendable row in
                    ComputeCodingAgentPopoverRow(
                        agent: row.agent,
                        isInstalled: row.isInstalled,
                        isEnabled: row.isEnabled,
                        phase: row.phase,
                        statusLabel: row.statusLabel,
                        isDark: isDark,
                        accent: accentColor
                    ) {
                        onToggle(row.agent)
                    }
                }
            }

            if showCodexHint {
                HimalayaRowDivider()
                VStack(alignment: .leading, spacing: 4) {
                    Text(l10n.computeAgentsCodexHintTitle)
                        .font(.system(size: 11))
                        .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    HStack(spacing: 8) {
                        Text(viewModel.codexLaunchCommand)
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(HimalayaColor.textPrimary(isDark))
                            .lineLimit(1)
                            .textSelection(.enabled)
                        Spacer(minLength: 4)
                        HimalayaSecondaryButton(
                            isCodexCopied ? l10n.computeCopiedShort : l10n.computeAgentsCopyCommandAction,
                            systemImage: "doc.on.doc",
                            isConfirmed: isCodexCopied
                        ) {
                            viewModel.copyCodexLaunchCommand()
                        }
                    }
                }
                .padding(.horizontal, 4)
            }

            HimalayaRowDivider()

            HStack(spacing: 8) {
                HimalayaPrimaryButton(
                    l10n.computeAgentsImportAction,
                    isLoading: viewModel.codingAgentActionPhase == .importing,
                    isDisabled: !canImport,
                    fullWidth: true
                ) {
                    viewModel.importSelectedCodingAgents()
                }
                HimalayaSecondaryButton(
                    l10n.computeAgentsCleanupAction,
                    isDisabled: !canCleanup,
                    fullWidth: true
                ) {
                    viewModel.cleanupCodingAgents(agents: nil)
                }
            }
        }
        .padding(10)
        .frame(width: 296)
    }

    private func statusText(for phase: CodingAgentBindingPhase, isInstalled: Bool) -> String {
        switch phase {
        case .notInstalled: return l10n.computeAgentsNotInstalledLabel
        case .readyToImport: return isInstalled ? l10n.computeAgentsPhaseReady : l10n.computeAgentsNotInstalledLabel
        case .imported: return l10n.computeAgentsPhaseImported
        case .staleNeedsCleanup: return l10n.computeAgentsPhaseStale
        case .modifiedByUser: return l10n.computeAgentsPhaseModified
        case .failed: return l10n.computeAgentsPhaseFailed
        }
    }
}

private struct ComputeCodingAgentPopoverRow: View {
    let agent: CodingAgentKind
    let isInstalled: Bool
    let isEnabled: Bool
    let phase: CodingAgentBindingPhase
    let statusLabel: String
    let isDark: Bool
    let accent: Color
    let onToggle: @MainActor @Sendable () -> Void

    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    nonisolated init(
        agent: CodingAgentKind,
        isInstalled: Bool,
        isEnabled: Bool,
        phase: CodingAgentBindingPhase,
        statusLabel: String,
        isDark: Bool,
        accent: Color,
        onToggle: @escaping @MainActor @Sendable () -> Void
    ) {
        self.agent = agent
        self.isInstalled = isInstalled
        self.isEnabled = isEnabled
        self.phase = phase
        self.statusLabel = statusLabel
        self.isDark = isDark
        self.accent = accent
        self.onToggle = onToggle
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        let badgeColor: Color = switch phase {
        case .imported: HimalayaColor.statusGreen(isDark)
        case .staleNeedsCleanup, .modifiedByUser: HimalayaColor.statusAmber(isDark)
        case .failed: HimalayaColor.statusRed(isDark)
        case .readyToImport, .notInstalled: HimalayaColor.textTertiary(isDark)
        }

        Button(action: onToggle) {
            HStack(spacing: 8) {
                HimalayaIcon(isEnabled ? "checkmark.square.fill" : "square", size: 13)
                    .foregroundStyle(isEnabled ? accent : HimalayaColor.textTertiary(isDark))
                    .frame(width: 14)
                    .accessibilityHidden(true)

                Text(agent.displayName)
                    .font(.system(size: 13, weight: isEnabled ? .medium : .regular))
                    .foregroundStyle(isInstalled ? HimalayaColor.textPrimary(isDark) : HimalayaColor.textTertiary(isDark))
                    .lineLimit(1)

                Spacer(minLength: 6)

                Text(statusLabel)
                    .font(.system(size: 11, weight: phase == .imported ? .medium : .regular))
                    .foregroundStyle(badgeColor)
                    .lineLimit(1)
            }
            .padding(.horizontal, 8)
            .frame(minHeight: 34)
            .background(isHovered ? HimalayaColor.hoverNeutral(isDark) : Color.clear, in: shape)
            .overlay(HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .focused($isFocused)
        .onHover { isHovered = $0 }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }
}

// MARK: - Reusable Popover Option Rows

private struct ComputeChoiceOptionRow: View {
    let title: String
    let subtitle: String
    let isSelected: Bool
    let isDark: Bool
    let accent: Color
    let onSelect: @MainActor @Sendable () -> Void

    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    nonisolated init(
        title: String,
        subtitle: String,
        isSelected: Bool,
        isDark: Bool,
        accent: Color,
        onSelect: @escaping @MainActor @Sendable () -> Void
    ) {
        self.title = title
        self.subtitle = subtitle
        self.isSelected = isSelected
        self.isDark = isDark
        self.accent = accent
        self.onSelect = onSelect
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        Button(action: onSelect) {
            HStack(alignment: .top, spacing: 8) {
                HimalayaIcon("checkmark", size: 11)
                    .foregroundStyle(accent)
                    .opacity(isSelected ? 1 : 0)
                    .frame(width: 14)
                    .padding(.top, 3)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                        .foregroundStyle(HimalayaColor.textPrimary(isDark))
                    Text(subtitle)
                        .font(.system(size: 11.5))
                        .foregroundStyle(HimalayaColor.textTertiary(isDark))
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                (isHovered || isSelected) ? HimalayaColor.selectedNeutral(isDark) : Color.clear,
                in: shape
            )
            .overlay(HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .focused($isFocused)
        .onHover { isHovered = $0 }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }
}

private struct ComputeIdleChoiceItem: Identifiable, Sendable {
    let minutes: Int
    let label: String
    var id: Int { minutes }
}

private struct ComputeSimpleChoiceRow: View {
    let label: String
    let isSelected: Bool
    let isDark: Bool
    let accent: Color
    let onSelect: @MainActor @Sendable () -> Void

    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    nonisolated init(
        label: String,
        isSelected: Bool,
        isDark: Bool,
        accent: Color,
        onSelect: @escaping @MainActor @Sendable () -> Void
    ) {
        self.label = label
        self.isSelected = isSelected
        self.isDark = isDark
        self.accent = accent
        self.onSelect = onSelect
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        Button(action: onSelect) {
            HStack(spacing: 8) {
                HimalayaIcon("checkmark", size: 11)
                    .foregroundStyle(accent)
                    .opacity(isSelected ? 1 : 0)
                    .frame(width: 14)
                    .accessibilityHidden(true)

                Text(label)
                    .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))

                Spacer()
            }
            .padding(.horizontal, 8)
            .frame(minHeight: 34)
            .background(
                (isHovered || isSelected) ? HimalayaColor.selectedNeutral(isDark) : Color.clear,
                in: shape
            )
            .overlay(HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .focused($isFocused)
        .onHover { isHovered = $0 }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }
}

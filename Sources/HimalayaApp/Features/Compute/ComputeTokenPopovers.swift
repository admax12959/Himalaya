import AppKit
import HimalayaCore
import HimalayaDesign
import SwiftUI

// MARK: - Token Popover Router (180ms Coyote Time + Global Mutex incl. Sniper Schedule — CE #14)

struct ComputeTokenPopoverRouter: View {
    let token: ComputePopoverToken
    @Bindable var viewModel: ComputeViewModel
    let l10n: L10n

    var body: some View {
        switch token {
        case .gpu: ComputeGPUPopoverView(viewModel: viewModel, l10n: l10n)
        case .drive: ComputeDrivePopoverView(viewModel: viewModel, l10n: l10n)
        case .model: ComputeModelPopoverView(viewModel: viewModel, l10n: l10n)
        case .hotSwapModel: ComputeHotSwapModelPopover(viewModel: viewModel, l10n: l10n)
        case .port, .cloudflare: ComputePortPopoverView(viewModel: viewModel, l10n: l10n)
        case .idleTimeout: ComputeIdlePopoverView(viewModel: viewModel, l10n: l10n)
        case .shutdownAction: ComputeShutdownPopoverView(viewModel: viewModel, l10n: l10n)
        case .connectionHealth: ComputeConnectionHealthPopoverView(viewModel: viewModel, l10n: l10n)
        case .codingAgents: ComputeCodingAgentsPopoverView(viewModel: viewModel, l10n: l10n)
        case .sniperSchedule: ComputeSniperSchedulePopover(viewModel: viewModel, l10n: l10n)
        case .account: ComputeAccountPopoverView(viewModel: viewModel, l10n: l10n)
        }
    }
}

// MARK: - 1. GPU Popover

private struct ComputeGPUPopoverView: View {
    @Bindable var viewModel: ComputeViewModel
    let l10n: L10n
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme

    var body: some View {
        let isDark = colorScheme == .dark, isBusy = viewModel.pipelineMachine.isBusy
        let accent = theme.accent, selectedGPU = viewModel.draftConfig.accelerator, rateUnit = l10n.computeCUPerHourUnit
        let onSelectGPU: @MainActor @Sendable (ColabAccelerator) -> Void = { [viewModel] gpu in
            viewModel.selectAccelerator(gpu)
            if !gpu.supports80GBStrictFilter { viewModel.sendUXEvent(.closePopover) }
        }

        ComputePopoverContainer(width: 280) {
            ComputePopoverHeader(l10n.computePopGPUTitle, isDark: isDark, helpText: l10n.computePopGPUTip, helpToken: .gpu, viewModel: viewModel)
            ForEach(ColabAccelerator.allCases) { @Sendable gpu in
                let isSelected = (selectedGPU == gpu)
                ComputeSelectableRow(isSelected: isSelected, isDark: isDark, hoverFill: HimalayaColor.selectedNeutral(isDark)) {
                    onSelectGPU(gpu)
                } label: {
                    HStack(spacing: 8) {
                        HimalayaIcon("checkmark", size: 11).foregroundStyle(accent).opacity(isSelected ? 1 : 0).frame(width: 14).accessibilityHidden(true)
                        Text("\(gpu.cliFlagValue) · \(Int(gpu.nominalVRAMGB)) GB")
                            .font(.system(size: 13, weight: isSelected ? .semibold : .regular)).foregroundStyle(HimalayaColor.textPrimary(isDark))
                        Spacer()
                        Text("\(String(format: "%.1f", gpu.estimatedCUPerHour)) \(rateUnit)")
                            .font(.system(size: 11.5)).monospacedDigit().foregroundStyle(HimalayaColor.textTertiary(isDark))
                    }
                }
            }
            if selectedGPU.supports80GBStrictFilter {
                HimalayaRowDivider()
                popoverSwitchRow(l10n.computePopA100StrictToggle, isOn: $viewModel.draftRequire80GB, disabled: isBusy, isDark: isDark)
            }
            if selectedGPU.supportsHighMem {
                popoverSwitchRow(l10n.computePopHighMemToggle, isOn: $viewModel.draftRequestHighMem, disabled: isBusy, isDark: isDark)
            }
        }
    }

    private func popoverSwitchRow(_ label: String, isOn: Binding<Bool>, disabled: Bool, isDark: Bool) -> some View {
        HStack(spacing: 8) {
            Text(label).font(.system(size: 12.5, weight: .medium)).foregroundStyle(HimalayaColor.textPrimary(isDark))
            Spacer()
            Toggle(label, isOn: isOn).labelsHidden().toggleStyle(HimalayaSwitchToggleStyle()).disabled(disabled)
        }
        .padding(.horizontal, 6)
    }
}

// MARK: - 2. Google Drive Popover

private struct ComputeDrivePopoverView: View {
    @Bindable var viewModel: ComputeViewModel
    let l10n: L10n
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme

    var body: some View {
        let isDark = colorScheme == .dark, mountDrive = viewModel.draftConfig.mountDrive, recipe = viewModel.draftConfig.recipe
        ComputePopoverContainer(width: 280) {
            ComputePopoverHeader(l10n.computePopDriveTitle, isDark: isDark)
            choiceRow(title: l10n.computeTokenMountDrive, subtitle: l10n.computePopDriveMountSub(for: recipe), isSelected: mountDrive, isDark: isDark, accent: theme.accent) {
                viewModel.setMountDrive(true); viewModel.sendUXEvent(.closePopover)
            }
            choiceRow(title: l10n.computeTokenNoDrive, subtitle: l10n.computePopDriveSkipSub(for: recipe), isSelected: !mountDrive, isDark: isDark, accent: theme.accent) {
                viewModel.setMountDrive(false); viewModel.sendUXEvent(.closePopover)
            }
        }
    }

    private func choiceRow(title: String, subtitle: String, isSelected: Bool, isDark: Bool, accent: Color, onSelect: @escaping @MainActor @Sendable () -> Void) -> some View {
        ComputeSelectableRow(isSelected: isSelected, isDark: isDark, minHeight: 34, verticalPadding: 6, hoverFill: HimalayaColor.selectedNeutral(isDark), onSelect: onSelect) {
            HStack(alignment: .top, spacing: 8) {
                HimalayaIcon("checkmark", size: 11).foregroundStyle(accent).opacity(isSelected ? 1 : 0).frame(width: 14).padding(.top, 3).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.system(size: 13, weight: isSelected ? .semibold : .regular)).foregroundStyle(HimalayaColor.textPrimary(isDark))
                    Text(subtitle).font(.system(size: 11.5)).foregroundStyle(HimalayaColor.textTertiary(isDark)).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
        }
    }
}

// MARK: - 3. Model & Quantization Popover (Favorites + Custom Models + Live HF Search)

private struct ComputeModelPopoverRowItem: Identifiable, Sendable, Equatable {
    enum Kind: Sendable, Equatable { case builtIn(ComputeModelSpec), custom(ComputeCustomModelEntry) }
    let id: String; let kind: Kind; let title: String; let subtitle: String?; let tokenBadge: String?
    let isSelected: Bool; let isFavorite: Bool
}

private struct ComputeModelPopoverView: View {
    @Bindable var viewModel: ComputeViewModel
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var searchText = ""
    @State private var isAddCustomExpanded = false
    @State private var customRepoDraft = ""
    @State private var customAliasDraft = ""
    @State private var showCustomRepoValidationError = false

    var body: some View {
        let isDark = colorScheme == .dark, accent = theme.accent, recipe = viewModel.draftConfig.recipe
        let savedCustoms = viewModel.savedCustomModels(for: recipe)
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let activeModelID = viewModel.draftConfig.modelID
        let activeCustomRepo = viewModel.draftConfig.customModelRepoID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasCustomRepo = activeCustomRepo.map { !$0.isEmpty } ?? false
        let isValidCustomQuery = CanonicalHFRepoID.normalize(query) != nil
        let queryAlreadySaved = isValidCustomQuery && viewModel.customModelEntry(repoID: query, recipe: recipe) != nil
        let blankName = l10n.computeBlankNotebookName, tokenBadgeLabel = l10n.computePopRequiresTokenBadge

        let partitioned = buildModelSections(recipe: recipe, savedCustoms: savedCustoms, query: query, activeModelID: activeModelID, activeCustomRepo: activeCustomRepo, hasCustomRepo: hasCustomRepo, blankName: blankName, tokenBadgeLabel: tokenBadgeLabel)
        let favoriteItems = partitioned.favorites
        let nonFavCustom = partitioned.nonFavCustom
        let nonFavBuiltIn = partitioned.nonFavBuiltIn
        let hasAnyLocal = !favoriteItems.isEmpty || !nonFavCustom.isEmpty || !nonFavBuiltIn.isEmpty

        let onSelect: @MainActor @Sendable (ComputeModelPopoverRowItem) -> Void = { [viewModel] item in
            switch item.kind {
            case .builtIn(let m): viewModel.selectBuiltInModel(m)
            case .custom(let e): viewModel.selectCustomModelRepo(e.repoID)
            }
            if recipe != .llm { viewModel.sendUXEvent(.closePopover) }
        }
        let onToggleFav: @MainActor @Sendable (ComputeModelPopoverRowItem) -> Void = { [viewModel] item in
            HimalayaHaptics.tap()
            switch item.kind {
            case .builtIn(let m): viewModel.toggleFavoriteBuiltInModel(m.id)
            case .custom(let e): viewModel.toggleFavoriteCustomModel(repoID: e.repoID, displayName: e.displayName, recipe: e.recipe)
            }
        }
        let onDeleteCustom: @MainActor @Sendable (ComputeCustomModelEntry) -> Void = { [viewModel] e in
            HimalayaHaptics.tap(); viewModel.removeCustomModel(repoID: e.repoID, recipe: e.recipe)
        }
        let applyCustomRepo: @MainActor @Sendable (String) -> Void = { [viewModel] repo in
            _ = viewModel.addCustomModel(repoID: repo, displayName: nil, recipe: recipe, selectImmediately: true)
            if recipe != .llm { viewModel.sendUXEvent(.closePopover) }
        }
        let toggleFavHF: @MainActor @Sendable (String) -> Void = { [viewModel] repo in
            HimalayaHaptics.tap(); viewModel.toggleFavoriteCustomModel(repoID: repo, displayName: nil, recipe: recipe)
        }

        ComputePopoverContainer(width: 360, padding: 10, spacing: 8) {
            HStack(spacing: 8) {
                Text(l10n.computePopModelTitle).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(HimalayaColor.textTertiary(isDark))
                Spacer(minLength: 4)
                if recipe != .notebook {
                    ComputeCompactHeaderPillButton(title: l10n.computePopModelAddCustomAction, systemImage: isAddCustomExpanded ? "chevron.up" : "plus", isActive: isAddCustomExpanded, isDark: isDark, accent: accent) {
                        withAnimation(HimalayaMotion.fast(reduceMotion: reduceMotion)) {
                            isAddCustomExpanded.toggle(); showCustomRepoValidationError = false
                            if isAddCustomExpanded && customRepoDraft.isEmpty && isValidCustomQuery { customRepoDraft = query }
                        }
                    }
                }
            }
            .padding(.horizontal, 4)

            if isAddCustomExpanded && recipe != .notebook { addCustomDraftCard(recipe: recipe, isDark: isDark) }

            if recipe != .notebook {
                TextField(l10n.computePopModelSearchPlaceholder, text: $searchText)
                    .himalayaInputChrome().accessibilityLabel(l10n.computePopModelSearchPlaceholder)
                    .onSubmit {
                        if isValidCustomQuery { applyCustomRepo(query); searchText = "" }
                        else if (favoriteItems.count + nonFavCustom.count + nonFavBuiltIn.count) == 1, let only = (favoriteItems + nonFavCustom + nonFavBuiltIn).first { onSelect(only) }
                        else if !hasAnyLocal, !viewModel.isSearchingHFModels, viewModel.hfSearchQuery == query, viewModel.hfSearchResults.count == 1, let onlyHF = viewModel.hfSearchResults.first { applyCustomRepo(onlyHF.repoID) }
                    }
            }

            if let activeCustomRepo, !activeCustomRepo.isEmpty, viewModel.customModelEntry(repoID: activeCustomRepo, recipe: recipe) == nil {
                HStack(spacing: 6) {
                    HimalayaIcon("checkmark.circle.fill", size: 11).foregroundStyle(accent).accessibilityHidden(true)
                    Text("\(l10n.computePopModelCurrentCustom): \(activeCustomRepo)").font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(HimalayaColor.textSecondary(isDark)).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 4)
                    ComputeRowMiniIconButton(systemImage: "star", helpText: l10n.computePopModelSaveFavoriteHelp, tint: HimalayaColor.textTertiary(isDark), isDark: isDark) { toggleFavHF(activeCustomRepo) }
                }
                .padding(.horizontal, 6)
            }

            HimalayaScrollView(.vertical, indicators: .overlay) {
                VStack(alignment: .leading, spacing: 8) {
                    if !favoriteItems.isEmpty { modelSection(title: l10n.computePopModelSectionFavorites, items: favoriteItems, isDark: isDark, accent: accent, onSelect: onSelect, onToggleFav: onToggleFav, onDelete: onDeleteCustom) }
                    if !nonFavCustom.isEmpty { modelSection(title: l10n.computePopModelSectionCustom, items: nonFavCustom, isDark: isDark, accent: accent, onSelect: onSelect, onToggleFav: onToggleFav, onDelete: onDeleteCustom) }
                    if !nonFavBuiltIn.isEmpty {
                        modelSection(title: (!favoriteItems.isEmpty || !nonFavCustom.isEmpty) ? l10n.computePopModelSectionRecommended : nil, items: nonFavBuiltIn, isDark: isDark, accent: accent, onSelect: onSelect, onToggleFav: onToggleFav, onDelete: onDeleteCustom)
                    }

                    if isValidCustomQuery && !queryAlreadySaved {
                        HimalayaSecondaryButton(l10n.computePopModelAddAndUse, systemImage: "plus.circle", fullWidth: true) {
                            applyCustomRepo(query); searchText = ""
                        }
                        .keyboardShortcut(.defaultAction)
                    } else if recipe == .llm && query.count >= 2 && !isValidCustomQuery {
                        liveHFSearchSection(query: query, hasAnyLocal: hasAnyLocal, activeCustomRepo: activeCustomRepo, tokenBadgeLabel: tokenBadgeLabel, recipe: recipe, isDark: isDark, accent: accent, applyCustomRepo: applyCustomRepo, toggleFavHF: toggleFavHF)
                    } else if !query.isEmpty && !hasAnyLocal && recipe != .notebook {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(l10n.computePopModelCustomGuide).font(.system(size: 11.5)).foregroundStyle(HimalayaColor.textSecondary(isDark)).fixedSize(horizontal: false, vertical: true).padding(.horizontal, 4)
                            searchOnHFButton(query: query, recipe: recipe)
                        }
                    }
                }
            }
            .frame(maxHeight: 280)

            if recipe == .llm {
                HimalayaRowDivider()
                ComputeQuantizationSegmentedControl(selection: $viewModel.draftQuantization, l10n: l10n, isDisabled: viewModel.pipelineMachine.isBusy)
                switch viewModel.currentVRAMEstimate {
                case .estimated(let b):
                    Text("\(String(format: "%.1f", b.requiredGB)) / \(String(format: "%.0f", b.capacityGB)) GB")
                        .font(.system(size: 11.5, weight: b.fits ? .regular : .semibold)).monospacedDigit()
                        .foregroundStyle(b.fits ? HimalayaColor.textTertiary(isDark) : HimalayaColor.statusRed(isDark)).padding(.horizontal, 4)
                case .incompatibleFormat:
                    Text(l10n.computeVRAMIncompatibleLLMGGUFLegend).font(.system(size: 11.5, weight: .medium)).foregroundStyle(HimalayaColor.statusRed(isDark)).padding(.horizontal, 4)
                case .unknown:
                    if viewModel.isFetchingCurrentModelMetadata {
                        HStack(spacing: 6) {
                            LeadingIndicatorSlot(idleContent: .none, isLoading: true, isConfirmed: false, checkmarkColor: HimalayaColor.statusGreen(isDark), spinnerTint: accent)
                            Text(l10n.computeVRAMFetchingLegend).font(.system(size: 11.5)).foregroundStyle(HimalayaColor.textSecondary(isDark))
                        }
                        .padding(.horizontal, 4)
                    } else {
                        Text(l10n.computeVRAMUnknownLegend).font(.system(size: 11.5)).foregroundStyle(HimalayaColor.statusAmber(isDark)).padding(.horizontal, 4)
                    }
                }
            }
        }
        .onAppear { viewModel.clearHFModelSearch(); viewModel.prefetchMissingCustomModelMetadata(for: viewModel.draftConfig.recipe) }
        .onDisappear { viewModel.clearHFModelSearch() }
        .onChange(of: searchText) { _, next in
            let currentRecipe = viewModel.draftConfig.recipe
            let trimmed = next.trimmingCharacters(in: .whitespacesAndNewlines)
            if let canonicalRepo = CanonicalHFRepoID.normalize(trimmed) {
                viewModel.clearHFModelSearch()
                viewModel.ensureCustomModelMetadataLoaded(repoID: canonicalRepo, recipe: currentRecipe)
            } else if currentRecipe == .llm {
                viewModel.updateHFModelSearchQuery(trimmed)
            }
        }
    }

    private func addCustomDraftCard(recipe: ComputeRecipe, isDark: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            TextField(l10n.computePopModelRepoPlaceholder, text: $customRepoDraft)
                .himalayaInputChrome(isError: showCustomRepoValidationError).accessibilityLabel(l10n.computePopModelRepoPlaceholder)
                .onChange(of: customRepoDraft) { _, _ in if showCustomRepoValidationError { showCustomRepoValidationError = false } }
                .onSubmit { submitCustomModelDraft(recipe: recipe) }
            TextField(l10n.computePopModelAliasPlaceholder, text: $customAliasDraft)
                .himalayaInputChrome().accessibilityLabel(l10n.computePopModelAliasPlaceholder)
                .onSubmit { submitCustomModelDraft(recipe: recipe) }
            if showCustomRepoValidationError {
                Text(l10n.computePopModelInvalidRepoHint).font(.system(size: 11, weight: .medium)).foregroundStyle(HimalayaColor.statusRed(isDark)).padding(.horizontal, 2)
            }
            HimalayaPrimaryButton(l10n.computePopModelAddAndUse, systemImage: "plus.circle.fill", fullWidth: true) { submitCustomModelDraft(recipe: recipe) }
        }
        .padding(8)
        .background(HimalayaColor.segmentedTrack(isDark).opacity(isDark ? 0.50 : 0.45), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
    }

    private func liveHFSearchSection(
        query: String, hasAnyLocal: Bool, activeCustomRepo: String?, tokenBadgeLabel: String, recipe: ComputeRecipe,
        isDark: Bool, accent: Color, applyCustomRepo: @escaping @MainActor @Sendable (String) -> Void, toggleFavHF: @escaping @MainActor @Sendable (String) -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if hasAnyLocal { HimalayaRowDivider() }
            HStack(spacing: 6) {
                Text(l10n.computePopModelLiveHFSectionTitle).font(.system(size: 11, weight: .semibold)).foregroundStyle(HimalayaColor.textTertiary(isDark))
                if viewModel.isSearchingHFModels {
                    LeadingIndicatorSlot(idleContent: .none, isLoading: true, isConfirmed: false, checkmarkColor: HimalayaColor.statusGreen(isDark), spinnerTint: accent)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 4)

            if !viewModel.hfSearchResults.isEmpty {
                let hfResults = viewModel.hfSearchResults
                let favSet = favoriteHFRepoIDs(in: hfResults, recipe: recipe)
                let unfavHelp = l10n.computePopModelUnfavoriteHelp, saveFavHelp = l10n.computePopModelSaveFavoriteHelp
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(hfResults) { @Sendable item in
                        let isFav = favSet.contains(item.repoID), isSel = (activeCustomRepo == item.repoID)
                        let dlText = Self.formatCompactDownloads(item.downloads)
                        ComputeSelectableRow(isSelected: isSel, isDark: isDark, minHeight: 32, trailingPadding: 4, hoverFill: HimalayaColor.selectedNeutral(isDark)) {
                            applyCustomRepo(item.repoID)
                        } label: {
                            HStack(spacing: 6) {
                                HimalayaIcon("checkmark", size: 11).foregroundStyle(accent).opacity(isSel ? 1 : 0).frame(width: 14).accessibilityHidden(true)
                                Text(item.repoID).font(.system(size: 12, weight: isSel ? .semibold : .regular)).foregroundStyle(HimalayaColor.textPrimary(isDark)).lineLimit(1).truncationMode(.middle)
                                Spacer(minLength: 4)
                                if item.isGated {
                                    Text(tokenBadgeLabel).font(.system(size: 10, weight: .semibold)).foregroundStyle(HimalayaColor.statusAmber(isDark))
                                        .padding(.horizontal, 5).padding(.vertical, 2).background(HimalayaColor.statusAmber(isDark).opacity(0.14), in: Capsule())
                                }
                                Text(dlText).font(.system(size: 11)).monospacedDigit().foregroundStyle(HimalayaColor.textTertiary(isDark))
                            }
                        } trailing: {
                            ComputeRowMiniIconButton(systemImage: isFav ? "star.fill" : "star", helpText: isFav ? unfavHelp : saveFavHelp, tint: isFav ? HimalayaColor.statusAmber(isDark) : HimalayaColor.textTertiary(isDark), isDark: isDark) {
                                toggleFavHF(item.repoID)
                            }
                        }
                    }
                }
            } else if viewModel.isSearchingHFModels {
                Text(l10n.computePopModelSearchingHF).font(.system(size: 11.5)).foregroundStyle(HimalayaColor.textTertiary(isDark)).padding(.horizontal, 4)
            } else {
                if let err = viewModel.hfSearchError {
                    Text(err).font(.system(size: 11.5)).foregroundStyle(HimalayaColor.statusAmber(isDark)).fixedSize(horizontal: false, vertical: true).padding(.horizontal, 4)
                } else {
                    Text(hasAnyLocal ? l10n.computePopModelHFSearchNoResults : l10n.computePopModelCustomGuide)
                        .font(.system(size: 11.5)).foregroundStyle(hasAnyLocal ? HimalayaColor.textTertiary(isDark) : HimalayaColor.textSecondary(isDark))
                        .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 4)
                }
                searchOnHFButton(query: query, recipe: recipe)
            }
        }
    }

    private func searchOnHFButton(query: String, recipe: ComputeRecipe) -> some View {
        let label = (recipe == .llm) ? l10n.computePopModelSearchOnHF : l10n.computePopModelSearchOnHFGeneral
        return HimalayaSecondaryButton(label, systemImage: "arrow.up.right.square", fullWidth: true) {
            var comps = URLComponents(string: "https://huggingface.co/models")
            var items: [URLQueryItem] = []
            if recipe == .llm { items.append(URLQueryItem(name: "library", value: "gguf")) }
            items.append(URLQueryItem(name: "sort", value: "trending"))
            if !query.isEmpty { items.append(URLQueryItem(name: "search", value: query)) }
            comps?.queryItems = items
            if let url = comps?.url { NSWorkspace.shared.open(url) }
        }
    }

    private func favoriteHFRepoIDs(in results: [ComputeHFModelSearchItem], recipe: ComputeRecipe) -> Set<String> {
        var favSet: Set<String> = []
        for item in results where viewModel.isFavoriteCustomModel(repoID: item.repoID, recipe: recipe) {
            favSet.insert(item.repoID)
        }
        return favSet
    }

    private func buildModelSections(
        recipe: ComputeRecipe, savedCustoms: [ComputeCustomModelEntry], query: String,
        activeModelID: String, activeCustomRepo: String?, hasCustomRepo: Bool,
        blankName: String, tokenBadgeLabel: String
    ) -> (favorites: [ComputeModelPopoverRowItem], nonFavCustom: [ComputeModelPopoverRowItem], nonFavBuiltIn: [ComputeModelPopoverRowItem]) {
        var favoriteItems: [ComputeModelPopoverRowItem] = []
        var nonFavCustom: [ComputeModelPopoverRowItem] = []
        var nonFavBuiltIn: [ComputeModelPopoverRowItem] = []
        let activeCustomKey = activeCustomRepo.flatMap { CanonicalHFRepoID.cacheKey($0) }
        for entry in savedCustoms {
            guard query.isEmpty || entry.displayName.localizedCaseInsensitiveContains(query) || entry.repoID.localizedCaseInsensitiveContains(query) else { continue }
            let isFav = viewModel.isFavoriteCustomModel(repoID: entry.repoID, recipe: recipe)
            let isSelected = hasCustomRepo && (activeCustomKey != nil ? activeCustomKey == CanonicalHFRepoID.cacheKey(entry.repoID) : activeCustomRepo == entry.repoID)
            let item = ComputeModelPopoverRowItem(id: "custom:\(entry.id)", kind: .custom(entry), title: entry.displayName, subtitle: entry.displayName == entry.repoID ? nil : entry.repoID, tokenBadge: nil, isSelected: isSelected, isFavorite: isFav)
            if isFav { favoriteItems.append(item) } else { nonFavCustom.append(item) }
        }
        for model in ComputeModelCatalog.models(for: recipe) {
            let title = model.id == "nb-blank" ? blankName : model.displayName
            guard query.isEmpty || title.localizedCaseInsensitiveContains(query) || (model.hfRepoID?.localizedCaseInsensitiveContains(query) ?? false) else { continue }
            let isFav = viewModel.isFavoriteBuiltInModel(model.id)
            let item = ComputeModelPopoverRowItem(id: "builtin:\(model.id)", kind: .builtIn(model), title: title, subtitle: nil, tokenBadge: model.requiresHFToken ? tokenBadgeLabel : nil, isSelected: !hasCustomRepo && activeModelID == model.id, isFavorite: isFav)
            if isFav { favoriteItems.append(item) } else { nonFavBuiltIn.append(item) }
        }
        return (favoriteItems, nonFavCustom, nonFavBuiltIn)
    }

    private func modelSection(
        title: String?, items: [ComputeModelPopoverRowItem], isDark: Bool, accent: Color,
        onSelect: @escaping @MainActor @Sendable (ComputeModelPopoverRowItem) -> Void,
        onToggleFav: @escaping @MainActor @Sendable (ComputeModelPopoverRowItem) -> Void,
        onDelete: @escaping @MainActor @Sendable (ComputeCustomModelEntry) -> Void
    ) -> some View {
        let favHelp = l10n.computePopModelFavoriteHelp, unfavHelp = l10n.computePopModelUnfavoriteHelp
        let deleteHelp = l10n.computePopModelDeleteCustomHelp, showStar = (viewModel.draftConfig.recipe != .notebook)

        return VStack(alignment: .leading, spacing: 3) {
            if let title { Text(title).font(.system(size: 11, weight: .semibold)).foregroundStyle(HimalayaColor.textTertiary(isDark)).padding(.horizontal, 6) }
            ForEach(items) { @Sendable item in
                let deleteEntry: ComputeCustomModelEntry? = if case .custom(let e) = item.kind { e } else { nil }
                ComputeSelectableRow(
                    isSelected: item.isSelected, isDark: isDark, minHeight: 34, trailingPadding: 4,
                    verticalPadding: item.subtitle == nil ? 0 : 4, hoverFill: HimalayaColor.selectedNeutral(isDark)
                ) {
                    onSelect(item)
                } label: {
                    HStack(spacing: 8) {
                        HimalayaIcon("checkmark", size: 11).foregroundStyle(accent).opacity(item.isSelected ? 1 : 0).frame(width: 14).accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(item.title).font(.system(size: 13, weight: item.isSelected ? .semibold : .regular)).foregroundStyle(HimalayaColor.textPrimary(isDark)).lineLimit(1).truncationMode(.middle)
                            if let sub = item.subtitle, !sub.isEmpty {
                                Text(sub).font(.system(size: 11)).foregroundStyle(HimalayaColor.textTertiary(isDark)).lineLimit(1).truncationMode(.middle)
                            }
                        }
                        Spacer(minLength: 4)
                        if let badge = item.tokenBadge {
                            Text(badge).font(.system(size: 10.5, weight: .semibold)).foregroundStyle(HimalayaColor.statusAmber(isDark))
                                .padding(.horizontal, 6).padding(.vertical, 2).background(HimalayaColor.statusAmber(isDark).opacity(0.14), in: Capsule())
                        }
                    }
                } trailing: {
                    if showStar {
                        ComputeRowMiniIconButton(systemImage: item.isFavorite ? "star.fill" : "star", helpText: item.isFavorite ? unfavHelp : favHelp, tint: item.isFavorite ? HimalayaColor.statusAmber(isDark) : HimalayaColor.textTertiary(isDark), isDark: isDark) {
                            onToggleFav(item)
                        }
                    }
                    if let entry = deleteEntry {
                        ComputeRowMiniIconButton(systemImage: "trash", helpText: deleteHelp, tint: HimalayaColor.textTertiary(isDark), isDark: isDark) {
                            onDelete(entry)
                        }
                    }
                }
            }
        }
    }

    private func submitCustomModelDraft(recipe: ComputeRecipe) {
        let trimmedRepo = customRepoDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard CanonicalHFRepoID.normalize(trimmedRepo) != nil else { showCustomRepoValidationError = true; return }
        let alias = customAliasDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        _ = viewModel.addCustomModel(repoID: trimmedRepo, displayName: alias.isEmpty ? nil : alias, recipe: recipe, selectImmediately: true)
        customRepoDraft = ""; customAliasDraft = ""; showCustomRepoValidationError = false
        withAnimation(HimalayaMotion.fast(reduceMotion: reduceMotion)) { isAddCustomExpanded = false }
        if recipe != .llm { viewModel.sendUXEvent(.closePopover) }
    }

    private nonisolated static func formatCompactDownloads(_ count: Int) -> String {
        if count >= 1_000_000 { return String(format: "%.1fM", Double(count) / 1_000_000.0) }
        if count >= 1_000 { return String(format: "%.1fk", Double(count) / 1_000.0) }
        return "\(max(0, count))"
    }
}

private struct ComputeCompactHeaderPillButton: View {
    let title: String; let systemImage: String; let isActive: Bool; let isDark: Bool; let accent: Color
    let action: @MainActor @Sendable () -> Void
    @State private var isHovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        Button(action: action) {
            HStack(spacing: 4) {
                HimalayaIcon(systemImage, size: 10).accessibilityHidden(true)
                Text(title).font(.system(size: 11.5, weight: .medium)).lineLimit(1)
            }
            .foregroundStyle(isActive ? accent : HimalayaColor.textSecondary(isDark))
            .padding(.horizontal, 8).frame(height: 24)
            .background(isActive ? accent.opacity(isDark ? 0.18 : 0.12) : (isHovered ? HimalayaColor.hoverNeutral(isDark) : Color.clear), in: shape)
            .overlay(shape.strokeBorder(isActive ? accent.opacity(0.35) : HimalayaColor.borderSubtle(isDark), lineWidth: 1).allowsHitTesting(false))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .himalayaKeyboardFocusRing(shape: shape)
        .help(title).accessibilityLabel(title).onHover { isHovered = $0 }
    }
}

// MARK: - 4. Port & Public Cloudflare Exposure Popover

private struct ComputePortPopoverView: View {
    @Bindable var viewModel: ComputeViewModel
    let l10n: L10n
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark, isBusy = viewModel.pipelineMachine.isBusy
        let portError = viewModel.portDraftValidationError ?? viewModel.draftConfig.portValidationError
        let slotPortError = viewModel.slotPortValidationError(for: viewModel.selectedSlotID)
        let conflictingAlias = viewModel.conflictingPortSlotAlias(for: viewModel.selectedSlotID)
        let parsedDraftPort = Int(viewModel.draftPortInput.trimmingCharacters(in: .whitespacesAndNewlines)) ?? viewModel.draftConfig.localPort
        let hasAnyPortError = (portError != nil || slotPortError != nil)
        let durationOptions: [HimalayaSegmentedOption<Int>] = [
            HimalayaSegmentedOption(ComputeGuardsConfig.sessionLifetimeCloudflareMinutes, title: l10n.computeCloudflareDurationSessionLifetimeShort),
            HimalayaSegmentedOption(30, title: "30m"),
            HimalayaSegmentedOption(60, title: "60m"),
            HimalayaSegmentedOption(120, title: "120m")
        ]

        ComputePopoverContainer(width: 280, padding: 10, spacing: 8) {
            ComputePopoverHeader(l10n.computePopPortTitle, isDark: isDark, helpText: l10n.computePopPortExplain, helpToken: .port, viewModel: viewModel)
            TextField(l10n.computePopPortPlaceholder, text: $viewModel.draftPortInput)
                .font(.system(size: 12.5, design: .monospaced)).monospacedDigit()
                .himalayaInputChrome(isError: hasAnyPortError).accessibilityLabel(l10n.computePopPortTitle)
                .disabled(isBusy).onSubmit { viewModel.commitPortDraft() }

            if let conflictingAlias {
                VStack(alignment: .leading, spacing: 6) {
                    Text(l10n.computeSlotPortConflictMessage(port: parsedDraftPort, ownerAlias: conflictingAlias))
                        .font(.system(size: 11.5, weight: .medium)).foregroundStyle(HimalayaColor.statusRed(isDark))
                        .fixedSize(horizontal: false, vertical: true)
                    HimalayaSecondaryButton(l10n.computeSlotAutoPickFreePortAction, isDisabled: isBusy, fullWidth: true) {
                        viewModel.autoPickFreePortForSelectedSlot()
                    }
                }
                .padding(.horizontal, 4)
            } else if let portError {
                Text(portError == .reservedByColab8080 ? l10n.computeBlockPort8080 : l10n.computeBlockPortRange)
                    .font(.system(size: 11.5, weight: .medium)).foregroundStyle(HimalayaColor.statusRed(isDark)).padding(.horizontal, 4)
            } else {
                Text("http://127.0.0.1:\(viewModel.draftConfig.localPort)\(viewModel.draftConfig.recipe.defaultEndpointPath)")
                    .font(.system(size: 11.5, design: .monospaced)).foregroundStyle(HimalayaColor.textTertiary(isDark)).padding(.horizontal, 4)
            }

            HimalayaRowDivider()
            HStack(spacing: 8) {
                Text(l10n.computePopPublicToggle).font(.system(size: 12.5, weight: .medium)).foregroundStyle(HimalayaColor.textPrimary(isDark))
                Spacer()
                Toggle(l10n.computePopPublicToggle, isOn: $viewModel.draftCloudflareEnabled).labelsHidden().toggleStyle(HimalayaSwitchToggleStyle()).disabled(isBusy)
            }
            .padding(.horizontal, 4)

            if viewModel.draftConfig.enableCloudflareTunnel {
                VStack(alignment: .leading, spacing: 5) {
                    Text(l10n.computePopPublicDuration).font(.system(size: 11.5)).foregroundStyle(HimalayaColor.textTertiary(isDark)).padding(.horizontal, 4)
                    HimalayaSegmentedControl(options: durationOptions, selection: $viewModel.draftCloudflareExposureMinutes).disabled(isBusy)
                    Text(viewModel.draftConfig.isCloudflareSessionLifetime ? l10n.computeCloudflareDurationSessionLifetimeNote : l10n.computeCloudflareDurationTimedNote)
                        .font(.system(size: 11)).foregroundStyle(HimalayaColor.textTertiary(isDark)).fixedSize(horizontal: false, vertical: true).padding(.horizontal, 4)
                    Text(viewModel.hasCFToken ? l10n.computeCloudflareModeNamedNote : l10n.computeCloudflareModeQuickNote)
                        .font(.system(size: 11)).foregroundStyle(viewModel.hasCFToken ? HimalayaColor.statusGreen(isDark) : HimalayaColor.textTertiary(isDark)).fixedSize(horizontal: false, vertical: true).padding(.horizontal, 4)
                }
            }
        }
    }
}

// MARK: - 5 & 6. Idle Timeout & Shutdown Action Popovers

private struct ComputeIdleChoiceItem: Identifiable, Sendable { let minutes: Int; let label: String; var id: Int { minutes } }

private struct ComputeIdlePopoverView: View {
    @Bindable var viewModel: ComputeViewModel
    let l10n: L10n
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme

    var body: some View {
        let isDark = colorScheme == .dark, accent = theme.accent, selected = viewModel.draftConfig.idleShutdownMinutes
        let options = buildIdleOptions()
        let onSelect: @MainActor @Sendable (Int) -> Void = { [viewModel] m in viewModel.setIdleShutdownMinutes(m); viewModel.sendUXEvent(.closePopover) }

        ComputePopoverContainer(width: 292) {
            ComputePopoverHeader(l10n.computePopIdleTitle, isDark: isDark)
            ForEach(options) { @Sendable item in
                let isSel = (selected == item.minutes)
                ComputeSelectableRow(isSelected: isSel, isDark: isDark, hoverFill: HimalayaColor.selectedNeutral(isDark)) {
                    onSelect(item.minutes)
                } label: {
                    HStack(spacing: 8) {
                        HimalayaIcon("checkmark", size: 11).foregroundStyle(accent).opacity(isSel ? 1 : 0).frame(width: 14).accessibilityHidden(true)
                        Text(item.label).font(.system(size: 13, weight: isSel ? .semibold : .regular)).foregroundStyle(HimalayaColor.textPrimary(isDark))
                        Spacer()
                    }
                }
            }
            if selected <= 0 {
                HimalayaRowDivider()
                if viewModel.guardsConfig.maxRunMinutes > 0 {
                    HStack(spacing: 8) {
                        Text(l10n.computeIdleNeverMaxRunWarning(ComputeViewModel.formatRunnableHoursMinutes(viewModel.guardsConfig.maxRunMinutes * 60, l10n: l10n)))
                            .font(.system(size: 11.5)).foregroundStyle(HimalayaColor.statusAmber(isDark)).fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 6)
                        HimalayaSecondaryButton(l10n.computeSetMaxRunUnlimitedAction) {
                            viewModel.guardsConfig.maxRunMinutes = ComputeGuardsConfig.unlimitedMaxRunMinutes
                        }
                        .fixedSize()
                    }
                    .padding(.top, 2)
                } else {
                    Text(l10n.computeIdleNeverUnlimitedNote)
                        .font(.system(size: 11.5)).foregroundStyle(HimalayaColor.textTertiary(isDark))
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 2)
                }
            }
        }
    }

    private func buildIdleOptions() -> [ComputeIdleChoiceItem] {
        var options: [ComputeIdleChoiceItem] = []
        for minutes in [15, 30, 60] {
            options.append(ComputeIdleChoiceItem(minutes: minutes, label: l10n.computeTokenIdleMinutes(minutes)))
        }
        options.append(ComputeIdleChoiceItem(minutes: ComputeGuardsConfig.neverIdleShutdownMinutes, label: l10n.computeIdleNeverOption))
        return options
    }
}

private struct ComputeShutdownPopoverView: View {
    @Bindable var viewModel: ComputeViewModel
    let l10n: L10n
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme

    var body: some View {
        let isDark = colorScheme == .dark, accent = theme.accent
        let saveLabel = viewModel.draftConfig.recipe == .comfyui ? l10n.computeTokenSaveWorksAndStop : l10n.computeTokenSaveAndStop

        ComputePopoverContainer(width: 280) {
            ComputePopoverHeader(l10n.computePopShutdownTitle, isDark: isDark)
            if viewModel.draftConfig.mountDrive {
                simpleRow(saveLabel, isSelected: viewModel.draftConfig.saveBeforeShutdown, isDark: isDark, accent: accent) {
                    viewModel.setSaveBeforeShutdown(true); viewModel.sendUXEvent(.closePopover)
                }
            } else {
                Text(l10n.computePopShutdownNeedsDrive).font(.system(size: 11.5)).foregroundStyle(HimalayaColor.textTertiary(isDark)).padding(.horizontal, 6)
            }
            simpleRow(l10n.computeTokenStopDirect, isSelected: !viewModel.draftConfig.effectiveSaveBeforeShutdown, isDark: isDark, accent: accent) {
                viewModel.setSaveBeforeShutdown(false); viewModel.sendUXEvent(.closePopover)
            }
        }
    }

    private func simpleRow(_ label: String, isSelected: Bool, isDark: Bool, accent: Color, onSelect: @escaping @MainActor @Sendable () -> Void) -> some View {
        ComputeSelectableRow(isSelected: isSelected, isDark: isDark, hoverFill: HimalayaColor.selectedNeutral(isDark), onSelect: onSelect) {
            HStack(spacing: 8) {
                HimalayaIcon("checkmark", size: 11).foregroundStyle(accent).opacity(isSelected ? 1 : 0).frame(width: 14).accessibilityHidden(true)
                Text(label).font(.system(size: 13, weight: isSelected ? .semibold : .regular)).foregroundStyle(HimalayaColor.textPrimary(isDark))
                Spacer()
            }
        }
    }
}

// MARK: - 7. Running Connection Health Detail Popover (P9: Zero-ICU Byte Formatting)

private struct ComputeConnectionHealthPopoverView: View {
    @Bindable var viewModel: ComputeViewModel
    let l10n: L10n
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark
        let endpoint = viewModel.pipelineMachine.activeEndpoint ?? "—"
        let driveMounted = (viewModel.driveConsentMachine.state == .mounted)
        let heartbeatValue: String = switch viewModel.kernelHeartbeatPhase {
        case .idle: l10n.computeKernelHeartbeatPending
        case .active(let at, let c): (at != nil && c > 0) ? "\(ComputeViewModel.formatClockHHMM(at!)) · #\(c)" : l10n.computeKernelHeartbeatPending
        case .degraded: l10n.computeKernelHeartbeatDegraded
        }
        let supportsArtifactSync = viewModel.supportsArtifactSyncForActiveRecipe
        let syncStatusValue: String = if !viewModel.artifactSyncConfig.enabled { l10n.computeArtifactSyncDisabledShort }
            else if viewModel.artifactSyncPhase == .syncing { l10n.computeArtifactSyncSyncingShort }
            else if viewModel.sessionSyncedArtifactsCount > 0 { l10n.computeArtifactSyncSyncedCount(viewModel.sessionSyncedArtifactsCount, sizeText: ComputeViewModel.formatByteCount(viewModel.sessionSyncedArtifactsBytes)) }
            else if case .failed = viewModel.artifactSyncPhase { l10n.computeKernelHeartbeatDegraded }
            else { l10n.computeArtifactSyncWaitingShort }

        let sshLabel: String = switch viewModel.tunnelMachine.state.sshPhase {
        case .connected: l10n.computeChannelConnectedShort
        case .connecting: l10n.computeChannelConnectingShort
        case .reconnecting(let a): l10n.computeChannelSSHReconnectingShort(a)
        case .failed: l10n.computeChannelFailedShort
        case .disabled: l10n.computeChannelOfflineShort
        }
        let cfLabel: String = switch viewModel.tunnelMachine.state.cloudflarePhase {
        case .active: (viewModel.activePublicExposure?.isSessionLifetime ?? true) ? l10n.computeChannelCloudflareSessionBadge : l10n.computeChannelActiveShort
        case .starting: l10n.computeChannelStartingShort
        case .failed: l10n.computeChannelFailedShort
        case .expired: l10n.computeChannelExpiredShort
        case .disabled: l10n.computeChannelDisabledShort
        }

        ComputePopoverContainer(width: 280, padding: 12, spacing: 8) {
            Text(l10n.computeHealthHealthy).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(HimalayaColor.textPrimary(isDark))
            VStack(alignment: .leading, spacing: 4) {
                metaRow("Endpoint", value: endpoint, isDark: isDark)
                metaRow(l10n.computeChannelSSHLabel, value: sshLabel, isDark: isDark)
                metaRow(l10n.computeChannelCloudflareLabel, value: cfLabel, isDark: isDark)
                metaRow("Google Drive", value: driveMounted ? l10n.computeCheckPassed : l10n.computeTokenNoDrive, isDark: isDark)
                metaRow(l10n.computeKernelHeartbeatLabel, value: heartbeatValue, isDark: isDark)
                if supportsArtifactSync { metaRow(l10n.computeArtifactSyncRowLabel, value: syncStatusValue, isDark: isDark) }
            }
            HimalayaRowDivider()
            if supportsArtifactSync {
                HStack(spacing: 8) {
                    HimalayaSecondaryButton(l10n.computeArtifactSyncNowAction, systemImage: "arrow.down.circle", isLoading: viewModel.artifactSyncPhase == .syncing, isDisabled: viewModel.artifactSyncPhase == .syncing, fullWidth: true) {
                        viewModel.triggerManualArtifactSync()
                    }
                    HimalayaIconButton(systemImage: "folder", helpText: l10n.computeArtifactSyncOpenFolderAction) {
                        viewModel.openLocalArtifactDirectory(); viewModel.sendUXEvent(.closePopover)
                    }
                }
            }
            HimalayaSecondaryButton(l10n.computeChannelRetrySSHAction, systemImage: "arrow.triangle.2.circlepath", fullWidth: true) {
                viewModel.forceReconnectNow(); viewModel.sendUXEvent(.closePopover)
            }
            HimalayaSecondaryButton(viewModel.tunnelMachine.isCloudflareActive ? l10n.computeChannelRestartAction + " Cloudflare" : l10n.computeChannelEnableCloudflareAction, systemImage: "cloud", fullWidth: true) {
                viewModel.retryOrEnableCloudflareChannel(); viewModel.sendUXEvent(.closePopover)
            }
        }
    }

    private func metaRow(_ label: String, value: String, isDark: Bool) -> some View {
        HStack {
            Text(label).font(.system(size: 11.5)).foregroundStyle(HimalayaColor.textTertiary(isDark))
            Spacer()
            Text(value).font(.system(size: 11.5, design: .monospaced)).foregroundStyle(HimalayaColor.textPrimary(isDark)).lineLimit(1).truncationMode(.middle)
        }
    }
}

// MARK: - 8. Running Local Coding Agents Popover

private struct ComputeCodingAgentRowModel: Identifiable, Sendable {
    let agent: CodingAgentKind; let isInstalled: Bool; let isEnabled: Bool; let phase: CodingAgentBindingPhase; let statusLabel: String
    var id: CodingAgentKind { agent }
}

private struct ComputeCodingAgentsPopoverView: View {
    @Bindable var viewModel: ComputeViewModel
    let l10n: L10n
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme

    var body: some View {
        let isDark = colorScheme == .dark, accent = theme.accent
        let isBusy = viewModel.codingAgentActionPhase == .importing || viewModel.codingAgentActionPhase == .cleaning
        let isCodexCopied = viewModel.codingAgentActionPhase == .copiedCodexCommand
        let rows = buildAgentRows()
        let onToggle: @MainActor @Sendable (CodingAgentKind) -> Void = { [viewModel] in viewModel.toggleCodingAgentEnabled($0) }
        let canImport = !isBusy && !viewModel.installedCodingAgents.isEmpty && viewModel.activeCodingAgentDescriptor != nil
        let canCleanup = !isBusy && (!viewModel.importedCodingAgents.isEmpty || !viewModel.staleCodingAgents.isEmpty)
        let showCodexHint = viewModel.codingAgentStatuses[.codex]?.isInstalled == true || viewModel.codingAgentStatuses[.codex]?.phase == .imported

        ComputePopoverContainer(width: 296, padding: 10, spacing: 8) {
            ComputePopoverHeader(l10n.computeAgentsPopoverTitle, isDark: isDark, helpText: l10n.computeAgentsHelpText, helpToken: .codingAgents, viewModel: viewModel)
            VStack(alignment: .leading, spacing: 2) {
                ForEach(rows) { @Sendable row in
                    let badgeColor: Color = switch row.phase {
                    case .imported: HimalayaColor.statusGreen(isDark)
                    case .staleNeedsCleanup, .modifiedByUser: HimalayaColor.statusAmber(isDark)
                    case .failed: HimalayaColor.statusRed(isDark)
                    case .readyToImport, .notInstalled: HimalayaColor.textTertiary(isDark)
                    }
                    ComputeSelectableRow(isSelected: false, isDark: isDark) { onToggle(row.agent) } label: {
                        HStack(spacing: 8) {
                            HimalayaIcon(row.isEnabled ? "checkmark.square.fill" : "square", size: 13)
                                .foregroundStyle(row.isEnabled ? accent : HimalayaColor.textTertiary(isDark)).frame(width: 14).accessibilityHidden(true)
                            Text(row.agent.displayName).font(.system(size: 13, weight: row.isEnabled ? .medium : .regular))
                                .foregroundStyle(row.isInstalled ? HimalayaColor.textPrimary(isDark) : HimalayaColor.textTertiary(isDark)).lineLimit(1)
                            Spacer(minLength: 6)
                            Text(row.statusLabel).font(.system(size: 11, weight: row.phase == .imported ? .medium : .regular)).foregroundStyle(badgeColor).lineLimit(1)
                        }
                    }
                }
            }

            if showCodexHint {
                HimalayaRowDivider()
                VStack(alignment: .leading, spacing: 4) {
                    Text(l10n.computeAgentsCodexHintTitle).font(.system(size: 11)).foregroundStyle(HimalayaColor.textTertiary(isDark))
                    HStack(spacing: 8) {
                        Text(viewModel.codexLaunchCommand).font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(HimalayaColor.textPrimary(isDark)).lineLimit(1).textSelection(.enabled)
                        Spacer(minLength: 4)
                        HimalayaSecondaryButton(isCodexCopied ? l10n.computeCopiedShort : l10n.computeAgentsCopyCommandAction, systemImage: "doc.on.doc", isConfirmed: isCodexCopied) {
                            viewModel.copyCodexLaunchCommand()
                        }
                    }
                }
                .padding(.horizontal, 4)
            }

            HimalayaRowDivider()
            HStack(spacing: 8) {
                HimalayaPrimaryButton(l10n.computeAgentsImportAction, isLoading: viewModel.codingAgentActionPhase == .importing, isDisabled: !canImport, fullWidth: true) { viewModel.importSelectedCodingAgents() }
                HimalayaSecondaryButton(l10n.computeAgentsCleanupAction, isDisabled: !canCleanup, fullWidth: true) { viewModel.cleanupCodingAgents(agents: nil) }
            }
        }
    }

    private func buildAgentRows() -> [ComputeCodingAgentRowModel] {
        var rows: [ComputeCodingAgentRowModel] = []
        for agent in CodingAgentKind.allCases {
            let state = viewModel.codingAgentStatuses[agent]
            let isInstalled = state?.isInstalled == true
            let phase = state?.phase ?? (isInstalled ? .readyToImport : .notInstalled)
            rows.append(ComputeCodingAgentRowModel(agent: agent, isInstalled: isInstalled, isEnabled: viewModel.agentPreferences.enabledAgents.contains(agent), phase: phase, statusLabel: statusText(for: phase, isInstalled: isInstalled)))
        }
        return rows
    }

    private func statusText(for phase: CodingAgentBindingPhase, isInstalled: Bool) -> String {
        switch phase {
        case .notInstalled: l10n.computeAgentsNotInstalledLabel
        case .readyToImport: isInstalled ? l10n.computeAgentsPhaseReady : l10n.computeAgentsNotInstalledLabel
        case .imported: l10n.computeAgentsPhaseImported
        case .staleNeedsCleanup: l10n.computeAgentsPhaseStale
        case .modifiedByUser: l10n.computeAgentsPhaseModified
        case .failed: l10n.computeAgentsPhaseFailed
        }
    }
}

// MARK: - 9. Per-Slot Google Account Picker Popover (DisplayLink-Safe, Multi-Account Concurrent)

private struct ComputeAccountPickerRowModel: Identifiable, Sendable, Equatable {
    let id: String
    let badge: String
    let email: String
    let balanceText: String
    let activeCountText: String?
    let isSelected: Bool
    let isExpired: Bool
}

struct ComputeAccountPopoverView: View {
    @Bindable var viewModel: ComputeViewModel
    let l10n: L10n
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme

    var body: some View {
        let isDark = colorScheme == .dark
        let accent = theme.accent
        let rows = buildAccountRows()
        let onSelect: @MainActor @Sendable (String) -> Void = { [viewModel] accountID in
            HimalayaHaptics.snap()
            _ = viewModel.setSelectedSlotAccount(accountID)
            viewModel.sendUXEvent(.closePopover)
        }

        ComputePopoverContainer(width: 308, padding: 10, spacing: 6) {
            ComputePopoverHeader(l10n.computePopAccountTitle, isDark: isDark)
            VStack(alignment: .leading, spacing: 2) {
                ForEach(rows) { @Sendable row in
                    ComputeSelectableRow(
                        isSelected: row.isSelected,
                        isDark: isDark,
                        minHeight: 38,
                        verticalPadding: 4,
                        hoverFill: HimalayaColor.selectedNeutral(isDark)
                    ) {
                        onSelect(row.id)
                    } label: {
                        HStack(spacing: 8) {
                            HimalayaIcon("checkmark", size: 11)
                                .foregroundStyle(accent)
                                .opacity(row.isSelected ? 1 : 0)
                                .frame(width: 14)
                                .accessibilityHidden(true)
                            Text(row.badge)
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(accent)
                                .frame(width: 18, height: 18)
                                .background(accent.opacity(isDark ? 0.18 : 0.12), in: Circle())
                            VStack(alignment: .leading, spacing: 1) {
                                Text(row.email)
                                    .font(.system(size: 12.5, weight: row.isSelected ? .semibold : .regular))
                                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                if let activeText = row.activeCountText {
                                    Text(activeText)
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(HimalayaColor.statusGreen(isDark))
                                        .lineLimit(1)
                                }
                            }
                            Spacer(minLength: 6)
                            Text(row.balanceText)
                                .font(.system(size: 11.5, weight: .medium))
                                .monospacedDigit()
                                .foregroundStyle(row.isExpired ? HimalayaColor.statusAmber(isDark) : HimalayaColor.textSecondary(isDark))
                                .lineLimit(1)
                        }
                    }
                }
            }
            HimalayaRowDivider()
            HimalayaSecondaryButton(l10n.computeBalanceManageLink, fullWidth: true) {
                viewModel.sendUXEvent(.closePopover)
                viewModel.openConfigCenter(pane: .account)
            }
        }
    }

    private func buildAccountRows() -> [ComputeAccountPickerRowModel] {
        let currentEffectiveID = viewModel.effectiveAccountID(for: viewModel.selectedSlotID)
        return viewModel.accounts.map { acct in
            let liveCU = viewModel.usageSnapshot(for: acct.id)?.balanceCU ?? acct.lastKnownBalanceCU
            let activeCount = viewModel.activeSlotCount(forAccount: acct.id)
            return ComputeAccountPickerRowModel(
                id: acct.id,
                badge: viewModel.accountBadge(for: acct.id) ?? "?",
                email: acct.email,
                balanceText: acct.isExpired ? l10n.computeBalanceExpired : (liveCU.map { String(format: "%.1f CU", $0) } ?? "—"),
                activeCountText: activeCount > 0 ? l10n.computeAccountActiveSlotsBadge(activeCount) : nil,
                isSelected: acct.id == currentEffectiveID,
                isExpired: acct.isExpired
            )
        }
    }
}

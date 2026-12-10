import HimalayaCore
import HimalayaDesign
import SwiftUI

private struct ComputeHotSwapRowItem: Identifiable, Sendable, Equatable {
    enum BadgeTone: Sendable, Equatable { case current, neutral, tight, overflow, missingToken, unknown }
    let id: String; let title: String; let subtitle: String?; let badgeText: String; let badgeTone: BadgeTone
    let isCurrentRunning: Bool; let isSelectedCandidate: Bool; let isOverflow: Bool; let target: ComputeModelSwapTarget
}

private enum ComputeHotSwapSelection: Equatable, Sendable {
    case builtIn(modelID: String, displayName: String)
    case custom(repoID: String, displayName: String)
}

/// Dedicated In-Place Model Hot-Swap Popover (380pt, Spacious, Two-Step Confirmation).
struct ComputeHotSwapModelPopover: View {
    @Bindable var viewModel: ComputeViewModel
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var searchText = ""
    @State private var selectedQuantization: QuantizationPreset = .auto
    @State private var selectedChoice: ComputeHotSwapSelection?
    @State private var confirmedUnknownVRAM = false

    var body: some View {
        let isDark = colorScheme == .dark, accent = theme.accent, green = HimalayaColor.statusGreen(isDark)
        let activeConfig = viewModel.effectiveExecutionConfig, recipe = activeConfig.recipe
        let activeGPU = viewModel.activeAllocationAccelerator ?? activeConfig.accelerator
        let vramCapacityGB = viewModel.effectiveHotSwapVRAMCapacityGB
        let roundedVRAMGB = max(1, Int(vramCapacityGB.rounded())), isBusy = viewModel.isModelHotSwapInFlight
        let activeCustomRepo = activeConfig.customModelRepoID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasActiveCustom = activeCustomRepo.map { !$0.isEmpty } ?? false
        let currentModelName = resolvedCurrentModelName(config: activeConfig)

        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedCustomQuery = ComputeCustomModelEntry.normalizedRepoID(query)
        let savedCustoms = viewModel.savedCustomModels(for: recipe)
        let effectiveQuant: QuantizationPreset = (recipe == .llm) ? selectedQuantization : activeConfig.quantization

        let built = buildSwapCatalogRows(
            recipe: recipe, activeConfig: activeConfig, activeCustomRepo: activeCustomRepo,
            hasActiveCustom: hasActiveCustom, savedCustoms: savedCustoms, query: query,
            normalizedCustomQuery: normalizedCustomQuery, effectiveQuant: effectiveQuant
        )
        let favoriteItems = built.favorites
        let nonFavCustom = built.nonFavCustom
        let nonFavBuiltIn = built.nonFavBuiltIn
        let adHocCustomRow = built.adHoc

        let pendingTarget = resolvedPendingTarget(activeConfig: activeConfig, effectiveQuant: effectiveQuant, currentModelDisplayName: currentModelName)
        let pendingVerdict = pendingTarget != nil ? viewModel.evaluateModelSwap(pendingTarget!, confirmedUnknownVRAM: confirmedUnknownVRAM) : nil
        let rawPendingVerdict = pendingTarget != nil ? viewModel.evaluateModelSwap(pendingTarget!, confirmedUnknownVRAM: false) : nil
        let subtitleText: String = if viewModel.pipelineMachine.isChannelUnavailable { l10n.computeHotSwapSubtitleChannelUnavailable }
            else if case .failed(_, _, _, _, false, _) = viewModel.modelSwapMachine.state { l10n.computeHotSwapSubtitleOldStopped }
            else { l10n.computeHotSwapSubtitleOnline }

        let onSelectRow: @MainActor @Sendable (ComputeHotSwapRowItem) -> Void = { [viewModel] item in
            HimalayaHaptics.tap(); confirmedUnknownVRAM = false
            if let customRepo = item.target.customModelRepoID {
                selectedChoice = .custom(repoID: customRepo, displayName: item.target.displayName)
                viewModel.ensureCustomModelMetadataLoaded(repoID: customRepo, recipe: recipe)
            } else {
                selectedChoice = .builtIn(modelID: item.target.modelID, displayName: item.target.displayName)
            }
        }

        ComputePopoverContainer(width: 380, padding: 16, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                SentenceFlowLayout(horizontalSpacing: 8, lineSpacing: 6) {
                    Text(l10n.computeHotSwapTitle).font(.system(size: 14, weight: .semibold)).foregroundStyle(HimalayaColor.textPrimary(isDark)).fixedSize(horizontal: true, vertical: false)
                    ComputeStatusPill(text: l10n.computeHotSwapPreservedGPUBadge(gpu: activeGPU.cliFlagValue, vramGB: roundedVRAMGB), tint: green, isDark: isDark)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Text(subtitleText).font(.system(size: 12)).foregroundStyle(HimalayaColor.textSecondary(isDark)).fixedSize(horizontal: false, vertical: true)
            }

            if recipe == .llm { ComputeQuantizationSegmentedControl(selection: $selectedQuantization, l10n: l10n, isDisabled: isBusy) }

            TextField(l10n.computePopModelSearchPlaceholder, text: $searchText)
                .himalayaInputChrome().accessibilityLabel(l10n.computePopModelSearchPlaceholder).disabled(isBusy)
                .onSubmit { if let adHocCustomRow { onSelectRow(adHocCustomRow) } }

            HimalayaScrollView(.vertical, indicators: .overlay) {
                VStack(alignment: .leading, spacing: 10) {
                    if let adHocCustomRow { hotSwapRow(item: adHocCustomRow, isDark: isDark, accent: accent) { onSelectRow(adHocCustomRow) } }
                    if !favoriteItems.isEmpty { modelSection(title: l10n.computePopModelSectionFavorites, items: favoriteItems, isDark: isDark, accent: accent, onSelect: onSelectRow) }
                    if !nonFavCustom.isEmpty { modelSection(title: l10n.computePopModelSectionCustom, items: nonFavCustom, isDark: isDark, accent: accent, onSelect: onSelectRow) }
                    if !nonFavBuiltIn.isEmpty {
                        modelSection(title: (!favoriteItems.isEmpty || !nonFavCustom.isEmpty) ? l10n.computePopModelSectionRecommended : nil, items: nonFavBuiltIn, isDark: isDark, accent: accent, onSelect: onSelectRow)
                    }
                }
                .padding(.vertical, 2)
            }
            .frame(maxHeight: 248)

            HimalayaRowDivider()
            confirmationFooter(activeConfig: activeConfig, currentModelDisplayName: currentModelName, pendingTarget: pendingTarget, pendingVerdict: pendingVerdict, rawPendingVerdict: rawPendingVerdict, vramCapacityGB: vramCapacityGB, isBusy: isBusy, isDark: isDark)
        }
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: pendingTarget)
        .onAppear {
            selectedQuantization = viewModel.effectiveExecutionConfig.quantization; selectedChoice = nil; confirmedUnknownVRAM = false
            viewModel.prefetchMissingCustomModelMetadata(for: viewModel.effectiveExecutionConfig.recipe)
        }
        .onChange(of: selectedQuantization) { _, _ in confirmedUnknownVRAM = false }
        .onChange(of: searchText) { _, next in
            if let repoID = ComputeCustomModelEntry.normalizedRepoID(next) {
                viewModel.ensureCustomModelMetadataLoaded(repoID: repoID, recipe: viewModel.effectiveExecutionConfig.recipe)
            }
        }
    }

    private func modelSection(title: String?, items: [ComputeHotSwapRowItem], isDark: Bool, accent: Color, onSelect: @escaping @MainActor @Sendable (ComputeHotSwapRowItem) -> Void) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            if let title { Text(title).font(.system(size: 11, weight: .semibold)).foregroundStyle(HimalayaColor.textTertiary(isDark)).padding(.horizontal, 6) }
            ForEach(items) { @Sendable item in
                hotSwapRow(item: item, isDark: isDark, accent: accent) { onSelect(item) }
            }
        }
    }

    private nonisolated func hotSwapRow(item: ComputeHotSwapRowItem, isDark: Bool, accent: Color, onSelect: @escaping @MainActor @Sendable () -> Void) -> some View {
        let green = HimalayaColor.statusGreen(isDark)
        let badgeColor: Color = switch item.badgeTone {
        case .current: green
        case .neutral: HimalayaColor.textSecondary(isDark)
        case .tight, .missingToken: HimalayaColor.statusAmber(isDark)
        case .overflow: HimalayaColor.statusRed(isDark)
        case .unknown: HimalayaColor.textTertiary(isDark)
        }
        let boldBadge = (item.badgeTone == .current || item.badgeTone == .overflow || item.badgeTone == .tight || item.badgeTone == .missingToken)
        return ComputeSelectableRow(
            isSelected: item.isSelectedCandidate, isDark: isDark, cornerRadius: 8, minHeight: 34,
            leadingPadding: 10, trailingPadding: 10, verticalPadding: 7,
            selectedFill: accent.opacity(isDark ? 0.15 : 0.10),
            borderColor: item.isSelectedCandidate ? accent.opacity(0.32) : nil,
            opacity: item.isOverflow ? 0.55 : 1.0, usePressStyle: true,
            accessibilityText: "\(item.title), \(item.badgeText)", onSelect: onSelect
        ) {
            HStack(spacing: 8) {
                if item.isCurrentRunning { Circle().fill(green).frame(width: 6, height: 6).accessibilityHidden(true) }
                VStack(alignment: .leading, spacing: 1) {
                    Text(item.title).font(.system(size: 13, weight: (item.isSelectedCandidate || item.isCurrentRunning) ? .semibold : .regular))
                        .foregroundStyle(HimalayaColor.textPrimary(isDark)).lineLimit(1).truncationMode(.middle)
                    if let sub = item.subtitle, !sub.isEmpty {
                        Text(sub).font(.system(size: 11)).foregroundStyle(HimalayaColor.textTertiary(isDark)).lineLimit(1).truncationMode(.middle)
                    }
                }
                Spacer(minLength: 8)
                Text(item.badgeText).font(.system(size: 11.5, weight: boldBadge ? .semibold : .regular)).monospacedDigit()
                    .foregroundStyle(badgeColor).lineLimit(1).fixedSize()
            }
        }
    }

    private func buildSwapCatalogRows(
        recipe: ComputeRecipe, activeConfig: ComputeDraftConfig, activeCustomRepo: String?,
        hasActiveCustom: Bool, savedCustoms: [ComputeCustomModelEntry], query: String,
        normalizedCustomQuery: String?, effectiveQuant: QuantizationPreset
    ) -> (favorites: [ComputeHotSwapRowItem], nonFavCustom: [ComputeHotSwapRowItem], nonFavBuiltIn: [ComputeHotSwapRowItem], adHoc: ComputeHotSwapRowItem?) {
        var favoriteItems: [ComputeHotSwapRowItem] = []
        var nonFavCustom: [ComputeHotSwapRowItem] = []
        var nonFavBuiltIn: [ComputeHotSwapRowItem] = []
        for entry in savedCustoms {
            guard query.isEmpty || entry.displayName.localizedCaseInsensitiveContains(query) || entry.repoID.localizedCaseInsensitiveContains(query) else { continue }
            let target = ComputeModelSwapTarget(recipe: recipe, modelID: activeConfig.modelID, customModelRepoID: entry.repoID, quantization: effectiveQuant, displayName: entry.displayName)
            let row = makeHotSwapRow(id: "custom:\(entry.id)", choice: .custom(repoID: entry.repoID, displayName: entry.displayName), title: entry.displayName, sub: entry.displayName == entry.repoID ? nil : entry.repoID, target: target, isCurrent: hasActiveCustom && activeCustomRepo == entry.repoID, activeConfig: activeConfig)
            if viewModel.isFavoriteCustomModel(repoID: entry.repoID, recipe: recipe) { favoriteItems.append(row) } else { nonFavCustom.append(row) }
        }
        for spec in ComputeModelCatalog.models(for: recipe) {
            guard query.isEmpty || spec.displayName.localizedCaseInsensitiveContains(query) || (spec.hfRepoID?.localizedCaseInsensitiveContains(query) ?? false) else { continue }
            let target = ComputeModelSwapTarget(recipe: recipe, modelID: spec.id, customModelRepoID: nil, quantization: effectiveQuant, displayName: spec.displayName)
            let row = makeHotSwapRow(id: "builtin:\(spec.id)", choice: .builtIn(modelID: spec.id, displayName: spec.displayName), title: spec.displayName, sub: nil, target: target, isCurrent: !hasActiveCustom && activeConfig.modelID == spec.id, activeConfig: activeConfig)
            if viewModel.isFavoriteBuiltInModel(spec.id) { favoriteItems.append(row) } else { nonFavBuiltIn.append(row) }
        }
        var adHoc: ComputeHotSwapRowItem? = nil
        if let repoID = normalizedCustomQuery, viewModel.customModelEntry(repoID: repoID, recipe: recipe) == nil {
            let displayName = ComputeCustomModelEntry.defaultDisplayName(for: repoID)
            let target = ComputeModelSwapTarget(recipe: recipe, modelID: activeConfig.modelID, customModelRepoID: repoID, quantization: effectiveQuant, displayName: displayName)
            adHoc = makeHotSwapRow(id: "adhoc:\(repoID)", choice: .custom(repoID: repoID, displayName: displayName), title: "\(l10n.computeHotSwapUseCustomRepoPrefix): \(displayName)", sub: repoID, target: target, isCurrent: hasActiveCustom && activeCustomRepo == repoID, activeConfig: activeConfig)
        }
        return (favoriteItems, nonFavCustom, nonFavBuiltIn, adHoc)
    }

    private func makeHotSwapRow(
        id: String, choice: ComputeHotSwapSelection, title: String, sub: String?,
        target: ComputeModelSwapTarget, isCurrent: Bool, activeConfig: ComputeDraftConfig
    ) -> ComputeHotSwapRowItem {
        let verdict = viewModel.evaluateModelSwap(target, confirmedUnknownVRAM: false)
        let (badge, tone, overflow) = Self.resolveBadge(verdict: verdict, isCurrentModel: isCurrent, isSameExact: target.matches(activeConfig), l10n: l10n)
        return ComputeHotSwapRowItem(id: id, title: title, subtitle: sub, badgeText: badge, badgeTone: tone, isCurrentRunning: isCurrent, isSelectedCandidate: selectedChoice == choice, isOverflow: overflow, target: target)
    }

    @ViewBuilder
    private func confirmationFooter(
        activeConfig: ComputeDraftConfig, currentModelDisplayName: String, pendingTarget: ComputeModelSwapTarget?,
        pendingVerdict: ComputeModelSwapVRAMVerdict?, rawPendingVerdict: ComputeModelSwapVRAMVerdict?,
        vramCapacityGB: Double, isBusy: Bool, isDark: Bool
    ) -> some View {
        if let target = pendingTarget, let verdict = pendingVerdict, verdict != .sameAsCurrent {
            let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
            let fromLabel = formattedSummaryName(name: currentModelDisplayName, recipe: activeConfig.recipe, quant: activeConfig.quantization)
            let toLabel = formattedSummaryName(name: target.displayName, recipe: target.recipe, quant: target.quantization)
            let isUnknown: Bool = if case .requiresUnknownVRAMConfirmation = rawPendingVerdict { true } else { false }

            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("\(fromLabel) → \(toLabel)").font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(HimalayaColor.textPrimary(isDark)).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 4)
                    if let b = verdict.estimate?.breakdown {
                        Text(String(format: "%.1f / %.0f GB", b.requiredGB, b.capacityGB))
                            .font(.system(size: 11.5, weight: .medium)).monospacedDigit()
                            .foregroundStyle(verdict.isHardBlocked ? HimalayaColor.statusRed(isDark) : (verdict.isTightWarning ? HimalayaColor.statusAmber(isDark) : HimalayaColor.textSecondary(isDark)))
                            .fixedSize()
                    }
                }
                if isUnknown {
                    HStack(spacing: 8) {
                        Toggle(l10n.computeHotSwapConfirmUnknownToggle, isOn: $confirmedUnknownVRAM).labelsHidden().toggleStyle(HimalayaSwitchToggleStyle()).disabled(isBusy)
                        Text(l10n.computeHotSwapConfirmUnknownToggle).font(.system(size: 11.5)).foregroundStyle(HimalayaColor.textSecondary(isDark)).fixedSize(horizontal: false, vertical: true)
                    }
                }
                switch verdict {
                case .vramOverflow(let est):
                    Text(l10n.computeHotSwapBlockedOverflowReason(requiredGB: est.breakdown.map { String(format: "%.1f", $0.requiredGB) } ?? "?", capacityGB: String(format: "%.0f", est.breakdown?.capacityGB ?? vramCapacityGB)))
                        .font(.system(size: 11.5, weight: .medium)).foregroundStyle(HimalayaColor.statusRed(isDark)).fixedSize(horizontal: false, vertical: true)
                case .missingHFToken(let modelName):
                    HStack(alignment: .center, spacing: 8) {
                        Text(l10n.computeHotSwapBlockedMissingTokenReason(modelName: modelName)).font(.system(size: 11.5, weight: .medium)).foregroundStyle(HimalayaColor.statusAmber(isDark)).fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 4)
                        HimalayaSecondaryButton(l10n.computeHotSwapConfigureTokenLink) { viewModel.sendUXEvent(.closePopover); viewModel.presentSheet(.secretEditor(.huggingFace)) }
                    }
                case .allowedWithTightWarning:
                    Text(l10n.computeHotSwapTightHint).font(.system(size: 11.5)).foregroundStyle(HimalayaColor.statusAmber(isDark)).fixedSize(horizontal: false, vertical: true)
                default: EmptyView()
                }
                HStack {
                    Spacer(minLength: 0)
                    HimalayaPrimaryButton(l10n.computeHotSwapActionButton, systemImage: "arrow.triangle.2.circlepath") {
                        if let customRepo = target.customModelRepoID, viewModel.customModelEntry(repoID: customRepo, recipe: target.recipe) == nil {
                            _ = viewModel.addCustomModel(repoID: customRepo, displayName: target.displayName, recipe: target.recipe, selectImmediately: false)
                        }
                        viewModel.startModelHotSwap(target: target, confirmedUnknownVRAM: confirmedUnknownVRAM)
                    }
                    .disabled(!verdict.isAllowed || isBusy)
                }
            }
            .padding(12)
            .background(HimalayaColor.segmentedTrack(isDark).opacity(isDark ? 0.52 : 0.44), in: shape)
            .overlay(shape.strokeBorder(HimalayaColor.borderSubtle(isDark), lineWidth: 1).allowsHitTesting(false))
        } else {
            Text(l10n.computeHotSwapSelectHint).font(.system(size: 12)).foregroundStyle(HimalayaColor.textTertiary(isDark))
                .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 4).padding(.vertical, 2)
        }
    }

    private func resolvedPendingTarget(activeConfig: ComputeDraftConfig, effectiveQuant: QuantizationPreset, currentModelDisplayName: String) -> ComputeModelSwapTarget? {
        if let choice = selectedChoice {
            let target: ComputeModelSwapTarget = switch choice {
            case .builtIn(let id, let name): ComputeModelSwapTarget(recipe: activeConfig.recipe, modelID: id, customModelRepoID: nil, quantization: effectiveQuant, displayName: name)
            case .custom(let repo, let name): ComputeModelSwapTarget(recipe: activeConfig.recipe, modelID: activeConfig.modelID, customModelRepoID: repo, quantization: effectiveQuant, displayName: name)
            }
            return target.matches(activeConfig) ? nil : target
        }
        guard activeConfig.recipe == .llm && effectiveQuant != activeConfig.quantization else { return nil }
        return ComputeModelSwapTarget(recipe: activeConfig.recipe, modelID: activeConfig.modelID, customModelRepoID: activeConfig.customModelRepoID, quantization: effectiveQuant, displayName: currentModelDisplayName)
    }

    private func resolvedCurrentModelName(config: ComputeDraftConfig) -> String {
        if let custom = config.customModelRepoID, !custom.isEmpty {
            return viewModel.customModelEntry(repoID: custom, recipe: config.recipe)?.displayName ?? ComputeCustomModelEntry.defaultDisplayName(for: custom)
        }
        return viewModel.modelSpec(for: config)?.displayName ?? config.modelID
    }

    private func formattedSummaryName(name: String, recipe: ComputeRecipe, quant: QuantizationPreset) -> String {
        recipe == .llm ? "\(name) (\(quant == .auto ? l10n.computePopQuantAuto : quant.rawValue))" : name
    }

    private static func resolveBadge(verdict: ComputeModelSwapVRAMVerdict, isCurrentModel: Bool, isSameExact: Bool, l10n: L10n) -> (String, ComputeHotSwapRowItem.BadgeTone, Bool) {
        if isSameExact { return (l10n.computeHotSwapCurrentTag, .current, false) }
        switch verdict {
        case .sameAsCurrent: return (l10n.computeHotSwapCurrentTag, .current, false)
        case .allowed(let est):
            if let req = est.breakdown?.requiredGB { return (String(format: "%.1f GB", req), .neutral, false) }
            return (isCurrentModel ? l10n.computeHotSwapCurrentTag : l10n.computeHotSwapBadgeUnknownVRAM, isCurrentModel ? .current : .unknown, false)
        case .allowedWithTightWarning(let est): return (l10n.computeHotSwapBadgeTight(gb: est.breakdown.map { String(format: "%.1f", $0.requiredGB) } ?? "?"), .tight, false)
        case .vramOverflow(let est): return (l10n.computeHotSwapBadgeOverflow(gb: est.breakdown.map { String(format: "%.1f", $0.requiredGB) } ?? "?"), .overflow, true)
        case .missingHFToken: return (l10n.computeHotSwapBadgeNeedsHFToken, .missingToken, false)
        case .requiresUnknownVRAMConfirmation: return (l10n.computeHotSwapBadgeUnknownVRAM, .unknown, false)
        case .unsupportedRecipe, .recipeMismatch: return ("—", .unknown, true)
        }
    }
}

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
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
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

// MARK: - 3. Model & Quantization Popover

private struct ComputeModelPopoverView: View {
    @Bindable var viewModel: ComputeViewModel
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme
    @State private var searchText = ""
    @State private var localQuantization: QuantizationPreset = .auto

    var body: some View {
        let isDark = colorScheme == .dark
        let accentColor = theme.accent
        let recipe = viewModel.draftConfig.recipe
        let allModels = ComputeModelCatalog.models(for: recipe)
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let filteredModels = query.isEmpty
            ? allModels
            : allModels.filter {
                $0.displayName.localizedCaseInsensitiveContains(query)
                    || ($0.hfRepoID?.localizedCaseInsensitiveContains(query) == true)
            }
        let activeModelID = viewModel.draftConfig.modelID
        let activeCustomRepo = viewModel.draftConfig.customModelRepoID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasCustomRepo = activeCustomRepo.map { !$0.isEmpty } ?? false
        let isValidCustomQuery = isValidHFRepoInput(query)
        let blankName = l10n.computeBlankNotebookName
        let tokenBadgeLabel = l10n.computePopRequiresTokenBadge
        let onSelectModel: @MainActor @Sendable (ComputeModelSpec) -> Void = { [viewModel] model in
            viewModel.selectBuiltInModel(model)
            if recipe != .llm {
                viewModel.sendUXEvent(.closePopover)
            }
        }
        let applyCustomRepo: @MainActor @Sendable (String) -> Void = { [viewModel] repo in
            viewModel.selectCustomModelRepo(repo)
            viewModel.sendUXEvent(.closePopover)
        }

        VStack(alignment: .leading, spacing: 8) {
            Text(l10n.computePopModelTitle)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                .padding(.horizontal, 4)

            if recipe != .notebook {
                TextField(l10n.computePopModelSearchPlaceholder, text: $searchText)
                    .himalayaInputChrome()
                    .accessibilityLabel(l10n.computePopModelSearchPlaceholder)
                    .onSubmit {
                        if isValidCustomQuery {
                            applyCustomRepo(query)
                        } else if filteredModels.count == 1, let onlyMatch = filteredModels.first {
                            onSelectModel(onlyMatch)
                        } else if filteredModels.isEmpty,
                                  viewModel.hfSearchResults.count == 1,
                                  let onlyHFMatch = viewModel.hfSearchResults.first
                        {
                            applyCustomRepo(onlyHFMatch.repoID)
                        }
                    }
            }

            if let activeCustomRepo, !activeCustomRepo.isEmpty {
                HStack(spacing: 6) {
                    HimalayaIcon("checkmark.circle.fill", size: 11)
                        .foregroundStyle(accentColor)
                        .accessibilityHidden(true)
                    Text("\(l10n.computePopModelCurrentCustom): \(activeCustomRepo)")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .padding(.horizontal, 6)
            }

            if !filteredModels.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(filteredModels) { @Sendable model in
                        ComputeModelOptionRow(
                            model: model,
                            displayTitle: model.id == "nb-blank" ? blankName : model.displayName,
                            tokenBadge: model.requiresHFToken ? tokenBadgeLabel : nil,
                            isSelected: !hasCustomRepo && activeModelID == model.id,
                            isDark: isDark,
                            accent: accentColor
                        ) {
                            onSelectModel(model)
                        }
                    }
                }
            }

            if isValidCustomQuery {
                HimalayaSecondaryButton(l10n.computePopCustomRepoApply, systemImage: "square.and.arrow.down", fullWidth: true) {
                    applyCustomRepo(query)
                }
                .keyboardShortcut(.defaultAction)
            } else if recipe == .llm && query.count >= 2 {
                VStack(alignment: .leading, spacing: 6) {
                    if !filteredModels.isEmpty {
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
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(hfResults) { @Sendable item in
                                ComputeHFSearchResultRow(
                                    item: item,
                                    isSelected: activeCustomRepo == item.repoID,
                                    tokenBadge: item.isGated ? tokenBadgeLabel : nil,
                                    downloadsLabel: Self.formatCompactDownloads(item.downloads),
                                    isDark: isDark,
                                    accent: accentColor
                                ) {
                                    applyCustomRepo(item.repoID)
                                }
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
                        } else if filteredModels.isEmpty {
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
            } else if !query.isEmpty && filteredModels.isEmpty && recipe != .notebook {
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
        .frame(width: 296)
        .onAppear {
            localQuantization = viewModel.draftConfig.quantization
        }
        .onDisappear {
            viewModel.clearHFModelSearch()
        }
        .onChange(of: searchText) { _, next in
            if viewModel.draftConfig.recipe == .llm {
                let trimmed = next.trimmingCharacters(in: .whitespacesAndNewlines)
                if isValidHFRepoInput(trimmed) {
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

    nonisolated private static func formatCompactDownloads(_ count: Int) -> String {
        if count >= 1_000_000 {
            return String(format: "%.1fM", Double(count) / 1_000_000.0)
        }
        if count >= 1_000 {
            return String(format: "%.1fk", Double(count) / 1_000.0)
        }
        return "\(max(0, count))"
    }

    private func isValidHFRepoInput(_ raw: String) -> Bool {
        let parts = raw.split(separator: "/", omittingEmptySubsequences: false)
        return parts.count == 2
            && !parts[0].isEmpty
            && !parts[1].isEmpty
            && !raw.contains(where: \.isWhitespace)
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

private struct ComputeHFSearchResultRow: View {
    let item: ComputeHFModelSearchItem
    let isSelected: Bool
    let tokenBadge: String?
    let downloadsLabel: String
    let isDark: Bool
    let accent: Color
    let onSelect: @MainActor @Sendable () -> Void

    @State private var isHovered = false

    nonisolated init(
        item: ComputeHFModelSearchItem,
        isSelected: Bool,
        tokenBadge: String?,
        downloadsLabel: String,
        isDark: Bool,
        accent: Color,
        onSelect: @escaping @MainActor @Sendable () -> Void
    ) {
        self.item = item
        self.isSelected = isSelected
        self.tokenBadge = tokenBadge
        self.downloadsLabel = downloadsLabel
        self.isDark = isDark
        self.accent = accent
        self.onSelect = onSelect
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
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
            .padding(.horizontal, 8)
            .frame(minHeight: 32)
            .background(
                (isHovered || isSelected) ? HimalayaColor.selectedNeutral(isDark) : Color.clear,
                in: shape
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}

private struct ComputeModelOptionRow: View {
    let model: ComputeModelSpec
    let displayTitle: String
    let tokenBadge: String?
    let isSelected: Bool
    let isDark: Bool
    let accent: Color
    let onSelect: @MainActor @Sendable () -> Void

    @State private var isHovered = false

    nonisolated init(
        model: ComputeModelSpec,
        displayTitle: String,
        tokenBadge: String?,
        isSelected: Bool,
        isDark: Bool,
        accent: Color,
        onSelect: @escaping @MainActor @Sendable () -> Void
    ) {
        self.model = model
        self.displayTitle = displayTitle
        self.tokenBadge = tokenBadge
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

                Text(displayTitle)
                    .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                    .lineLimit(1)

                Spacer()

                if let tokenBadge {
                    Text(tokenBadge)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(HimalayaColor.statusAmber(isDark))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(HimalayaColor.statusAmber(isDark).opacity(0.14), in: Capsule())
                }
            }
            .padding(.horizontal, 8)
            .frame(minHeight: 34)
            .background(
                (isHovered || isSelected) ? HimalayaColor.selectedNeutral(isDark) : Color.clear,
                in: shape
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}

// MARK: - 4. Port & Public Cloudflare Exposure Popover

private struct ComputePortPopoverView: View {
    @Bindable var viewModel: ComputeViewModel
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme
    @State private var localPortText: String = ""
    @State private var localCloudflareEnabled: Bool = false
    @State private var localCloudflareMinutes: Int = 30

    var body: some View {
        let isDark = colorScheme == .dark
        let portError = viewModel.portDraftValidationError ?? viewModel.draftConfig.portValidationError
        let durationOptions: [HimalayaSegmentedOption<Int>] = [
            HimalayaSegmentedOption(15, title: "15m"),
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
                VStack(alignment: .leading, spacing: 4) {
                    Text(l10n.computePopPublicDuration)
                        .font(.system(size: 11.5))
                        .foregroundStyle(HimalayaColor.textTertiary(isDark))
                        .padding(.horizontal, 4)
                    HimalayaSegmentedControl(
                        options: durationOptions,
                        selection: $localCloudflareMinutes
                    )
                    .disabled(viewModel.pipelineMachine.isBusy)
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

        VStack(alignment: .leading, spacing: 8) {
            Text(l10n.computeHealthHealthy)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(HimalayaColor.textPrimary(isDark))

            VStack(alignment: .leading, spacing: 4) {
                healthMetaRow(label: "Endpoint", value: endpoint, isDark: isDark)
                healthMetaRow(
                    label: "Google Drive",
                    value: driveMounted ? l10n.computeCheckPassed : l10n.computeTokenNoDrive,
                    isDark: isDark
                )
                healthMetaRow(
                    label: l10n.computePublicLinkLabel,
                    value: viewModel.activePublicExposure != nil ? l10n.computeCheckPassed : l10n.computeCheckOptionalUnset,
                    isDark: isDark
                )
            }

            HimalayaRowDivider()

            HimalayaSecondaryButton(l10n.computeReconnectTunnel, systemImage: "arrow.triangle.2.circlepath", fullWidth: true) {
                viewModel.triggerManualTunnelReconnect()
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
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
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
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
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
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}

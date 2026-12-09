import HimalayaCore
import HimalayaDesign
import SwiftUI

// MARK: - Native Nonisolated Flow Layout (DisplayLink-Safe, Zero GeometryReader)

/// Custom `nonisolated` SwiftUI `Layout` that flows Chinese/English sentence connectors and
/// interactive token pills across lines with consistent line height and zero vertical jump.
public struct SentenceFlowLayout: Layout, Sendable {
    public let horizontalSpacing: CGFloat
    public let lineSpacing: CGFloat

    public struct Cache: Sendable {
        var intrinsicSizes: [CGSize] = []
    }

    public nonisolated init(horizontalSpacing: CGFloat = 2, lineSpacing: CGFloat = 10) {
        self.horizontalSpacing = horizontalSpacing
        self.lineSpacing = lineSpacing
    }

    public nonisolated func makeCache(subviews: Subviews) -> Cache {
        Cache(intrinsicSizes: measureIntrinsicSizes(subviews: subviews))
    }

    public nonisolated func updateCache(_ cache: inout Cache, subviews: Subviews) {
        cache.intrinsicSizes = measureIntrinsicSizes(subviews: subviews)
    }

    public nonisolated func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout Cache
    ) -> CGSize {
        if cache.intrinsicSizes.count != subviews.count {
            cache.intrinsicSizes = measureIntrinsicSizes(subviews: subviews)
        }
        let maxWidth: CGFloat = if let w = proposal.width, w.isFinite, w > 0 {
            w
        } else {
            .greatestFiniteMagnitude
        }
        let rows = computeRows(maxWidth: maxWidth, intrinsicSizes: cache.intrinsicSizes)
        var totalHeight: CGFloat = 0
        var widestRow: CGFloat = 0

        for (rowIndex, row) in rows.enumerated() {
            if rowIndex > 0 {
                totalHeight += lineSpacing
            }
            totalHeight += row.height
            widestRow = max(widestRow, row.width)
        }
        let resolvedWidth: CGFloat = if let w = proposal.width, w.isFinite, w >= 0 {
            w
        } else {
            widestRow
        }
        return CGSize(
            width: resolvedWidth.isFinite ? max(0, resolvedWidth) : 0,
            height: totalHeight.isFinite ? max(0, totalHeight) : 0
        )
    }

    public nonisolated func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout Cache
    ) {
        guard bounds.minX.isFinite,
              bounds.minY.isFinite,
              bounds.width.isFinite,
              bounds.height.isFinite,
              bounds.width >= 0,
              bounds.height >= 0
        else { return }

        if cache.intrinsicSizes.count != subviews.count {
            cache.intrinsicSizes = measureIntrinsicSizes(subviews: subviews)
        }
        let rows = computeRows(maxWidth: bounds.width, intrinsicSizes: cache.intrinsicSizes)
        var cursorY = bounds.minY

        for row in rows {
            var cursorX = bounds.minX
            for item in row.items {
                let clampedWidth = min(item.size.width, bounds.width)
                let itemHeight = item.size.height
                let yOffset = floor(max(0, row.height - itemHeight) * 0.5)
                let placeX = cursorX
                let placeY = cursorY + yOffset

                guard placeX.isFinite,
                      placeY.isFinite,
                      clampedWidth.isFinite,
                      itemHeight.isFinite,
                      clampedWidth >= 0,
                      itemHeight >= 0
                else { continue }

                subviews[item.index].place(
                    at: CGPoint(x: placeX, y: placeY),
                    anchor: .topLeading,
                    proposal: ProposedViewSize(width: clampedWidth, height: itemHeight)
                )
                cursorX += clampedWidth + horizontalSpacing
            }
            cursorY += row.height + lineSpacing
        }
    }

    private struct RowItem {
        let index: Int
        let size: CGSize
    }

    private struct Row {
        var items: [RowItem] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private nonisolated func measureIntrinsicSizes(subviews: Subviews) -> [CGSize] {
        subviews.map { subview in
            sanitizeSize(subview.sizeThatFits(.unspecified))
        }
    }

    private nonisolated func sanitizeSize(_ raw: CGSize) -> CGSize {
        let width = (raw.width.isFinite && raw.width > 0) ? raw.width : 0
        let height = (raw.height.isFinite && raw.height > 0) ? raw.height : 0
        return CGSize(width: width, height: height)
    }

    private nonisolated func computeRows(maxWidth: CGFloat, intrinsicSizes: [CGSize]) -> [Row] {
        guard !intrinsicSizes.isEmpty else { return [] }
        let hasFiniteLimit = maxWidth.isFinite && maxWidth > 0 && maxWidth < .greatestFiniteMagnitude
        let limit = hasFiniteLimit ? maxWidth : CGFloat.greatestFiniteMagnitude
        var rows: [Row] = []
        var current = Row()

        for (index, rawSize) in intrinsicSizes.enumerated() {
            let clean = sanitizeSize(rawSize)
            let clampedWidth = hasFiniteLimit ? min(clean.width, limit) : clean.width
            let size = CGSize(width: clampedWidth, height: clean.height)
            let proposedWidth = current.items.isEmpty
                ? size.width
                : current.width + horizontalSpacing + size.width

            if !current.items.isEmpty && proposedWidth > limit {
                rows.append(current)
                current = Row(
                    items: [RowItem(index: index, size: size)],
                    width: size.width,
                    height: size.height
                )
            } else {
                current.items.append(RowItem(index: index, size: size))
                current.width = proposedWidth
                current.height = max(current.height, size.height)
            }
        }
        if !current.items.isEmpty {
            rows.append(current)
        }
        return rows
    }
}

// MARK: - Sentence Rendering Mode & Step Progress State

public enum ComputeSentenceRenderMode: Equatable, Sendable {
    case editable
    case progress(activeStep: ComputeSentenceStep)
    case receipt
}

public enum ComputeSentenceStep: Int, Equatable, Sendable, CaseIterable {
    case gpu = 0
    case drive = 1
    case model = 2
    case port = 3
}

public enum ComputeTokenProgressVisual: Equatable, Sendable {
    case editable
    case pending
    case active(isWarning: Bool)
    case done
    case skipped
    case receipt
    case hotSwappable
    case hotSwapping
    case hotSwapConfirmed
}

// MARK: - V9 Single-Sentence Composer (Editable / Progress / Receipt)

struct ComputeSentenceComposerView: View {
    @Bindable var viewModel: ComputeViewModel
    let l10n: L10n
    let mode: ComputeSentenceRenderMode
    let isCompact: Bool

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let isDark = colorScheme == .dark
        let config = (mode == .editable) ? viewModel.draftConfig : viewModel.effectiveExecutionConfig
        let isReceipt = (mode == .receipt)
        let fontSize: CGFloat = isReceipt ? 15 : (isCompact ? 18 : 20)
        let lineSpacing: CGFloat = isReceipt ? 4 : (isCompact ? 8 : 10)
        let connectorColor: Color = isReceipt
            ? HimalayaColor.textSecondary(isDark)
            : HimalayaColor.textSecondary(isDark)
        let isFlashActive = viewModel.stageUXMachine.hitstopPhase.isPresetFlashActive

        let gpuLabel = formattedGPULabel(config: config)
        let driveLabel = config.mountDrive ? l10n.computeTokenMountDrive : l10n.computeTokenNoDrive
        let portLabel = l10n.computeTokenLocalPort(config.localPort)
        let idleLabel = l10n.computeTokenIdleMinutes(config.idleShutdownMinutes)
        let shutdownLabel = resolvedShutdownLabel(config: config)
        let showStrict40GBClause = config.effectiveRequire80GB
        let showPublicAddon = config.enableCloudflareTunnel

        let isHotSwappableReceipt = isReceipt && viewModel.canHotSwapModelInCurrentState
        let modelToken: ComputePopoverToken = isHotSwappableReceipt ? .hotSwapModel : .model
        let modelVisual: ComputeTokenProgressVisual = resolvedModelTokenVisual(isHotSwappableReceipt: isHotSwappableReceipt)
        let modelTitle: String = resolvedModelDisplayTitle(config: config, isHotSwappableReceipt: isHotSwappableReceipt)
        let modelHelp: String = isHotSwappableReceipt ? l10n.computeHotSwapHelpText : modelHelpText(config: config)

        SentenceFlowLayout(horizontalSpacing: isReceipt ? 1 : 2, lineSpacing: lineSpacing) {
            connectorText(l10n.computeSentenceUse, size: fontSize, color: connectorColor, isReceipt: isReceipt)

            ComputeSentenceTokenPill(
                token: .gpu,
                title: gpuLabel,
                helpText: l10n.computeHelpGPU,
                visual: tokenVisual(for: .gpu, skipped: false),
                fontSize: fontSize,
                isInvalid: false,
                isFlashing: isFlashActive,
                viewModel: viewModel,
                l10n: l10n
            )

            if showStrict40GBClause {
                connectorText(l10n.computeSentenceNo40GB, size: fontSize, color: connectorColor, isReceipt: isReceipt)
            }

            connectorText(l10n.computeSentenceComma, size: fontSize, color: connectorColor, isReceipt: isReceipt)

            ComputeSentenceTokenPill(
                token: .drive,
                title: driveLabel,
                helpText: l10n.computeHelpDrive,
                visual: tokenVisual(for: .drive, skipped: !config.mountDrive),
                fontSize: fontSize,
                isInvalid: false,
                isFlashing: isFlashActive,
                viewModel: viewModel,
                l10n: l10n
            )

            connectorText(l10n.computeSentenceComma + recipeVerb(for: config.recipe), size: fontSize, color: connectorColor, isReceipt: isReceipt)

            ComputeSentenceTokenPill(
                token: modelToken,
                title: modelTitle,
                helpText: modelHelp,
                visual: modelVisual,
                fontSize: fontSize,
                isInvalid: false,
                isFlashing: isFlashActive,
                viewModel: viewModel,
                l10n: l10n
            )

            connectorText(l10n.computeSentenceComma + l10n.computeSentenceViaPortPrefix, size: fontSize, color: connectorColor, isReceipt: isReceipt)

            ComputeSentenceTokenPill(
                token: .port,
                title: portLabel,
                helpText: l10n.computeHelpPort,
                visual: tokenVisual(for: .port, skipped: false),
                fontSize: fontSize,
                isInvalid: !config.isPortValid,
                isFlashing: isFlashActive,
                viewModel: viewModel,
                l10n: l10n
            )

            if showPublicAddon {
                connectorText(
                    l10n.computeTokenPublicLinkAddon(config.cloudflareExposureMinutes),
                    size: fontSize,
                    color: HimalayaColor.textTertiary(isDark),
                    isReceipt: isReceipt
                )
            }

            connectorText(l10n.computeSentenceViaPortSuffix, size: fontSize, color: connectorColor, isReceipt: isReceipt)

            if !isReceipt {
                connectorText(l10n.computeSentenceIdlePrefix, size: fontSize, color: connectorColor, isReceipt: false)

                ComputeSentenceTokenPill(
                    token: .idleTimeout,
                    title: idleLabel,
                    helpText: l10n.computeHelpIdle,
                    visual: mode == .editable ? .editable : .pending,
                    fontSize: fontSize,
                    isInvalid: false,
                    isFlashing: isFlashActive,
                    viewModel: viewModel,
                    l10n: l10n
                )

                connectorText(l10n.computeSentenceIdleMid, size: fontSize, color: connectorColor, isReceipt: false)

                if config.mountDrive {
                    ComputeSentenceTokenPill(
                        token: .shutdownAction,
                        title: shutdownLabel,
                        helpText: l10n.computeHelpShutdown,
                        visual: mode == .editable ? .editable : .pending,
                        fontSize: fontSize,
                        isInvalid: false,
                        isFlashing: isFlashActive,
                        viewModel: viewModel,
                        l10n: l10n
                    )
                } else {
                    Text(shutdownLabel)
                        .font(.system(size: fontSize, weight: .semibold, design: .default))
                        .foregroundStyle(
                            mode == .editable
                                ? HimalayaColor.textPrimary(isDark)
                                : HimalayaColor.textTertiary(isDark)
                        )
                        .fixedSize()
                }

                connectorText(l10n.computeSentencePeriod, size: fontSize, color: connectorColor, isReceipt: false)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(HimalayaMotion.standard(reduceMotion: reduceMotion), value: mode)
    }

    private func connectorText(_ text: String, size: CGFloat, color: Color, isReceipt: Bool) -> some View {
        Text(text)
            .font(.system(size: size, weight: isReceipt ? .regular : .regular))
            .foregroundStyle(color)
            .fixedSize()
    }

    private func tokenVisual(for step: ComputeSentenceStep, skipped: Bool) -> ComputeTokenProgressVisual {
        switch mode {
        case .editable:
            return .editable
        case .receipt:
            return .receipt
        case .progress(let activeStep):
            if skipped && step == .drive {
                return .skipped
            }
            if step.rawValue < activeStep.rawValue {
                return .done
            }
            if step == activeStep {
                let isWarn = (step == .drive && viewModel.driveConsentMachine.isInFlight)
                return .active(isWarning: isWarn)
            }
            return .pending
        }
    }

    private func formattedGPULabel(config: ComputeDraftConfig) -> String {
        let gpu = viewModel.activeAllocationAccelerator ?? config.accelerator
        let vram: Int = if let measured = viewModel.activeMeasuredVRAMGB, measured > 0 {
            Int(measured.rounded())
        } else {
            Int(gpu.nominalVRAMGB.rounded())
        }
        return "\(gpu.cliFlagValue) · \(vram) GB"
    }

    private func resolvedModelTokenVisual(isHotSwappableReceipt: Bool) -> ComputeTokenProgressVisual {
        guard isHotSwappableReceipt else {
            return tokenVisual(for: .model, skipped: false)
        }
        switch viewModel.modelSwapMachine.state {
        case .swapping, .canceling:
            return .hotSwapping
        case .succeeded:
            return .hotSwapConfirmed
        case .idle, .failed:
            return .hotSwappable
        }
    }

    private func resolvedModelDisplayTitle(config: ComputeDraftConfig, isHotSwappableReceipt: Bool) -> String {
        if isHotSwappableReceipt,
           viewModel.modelSwapMachine.isBusy,
           let target = viewModel.modelSwapMachine.activeTarget
        {
            return formattedModelLabel(config: target.applying(to: config))
        }
        return formattedModelLabel(config: config)
    }

    private func formattedModelLabel(config: ComputeDraftConfig) -> String {
        let name: String
        if let custom = config.customModelRepoID, !custom.isEmpty {
            name = viewModel.customModelEntry(repoID: custom, recipe: config.recipe)?.displayName
                ?? ComputeCustomModelEntry.defaultDisplayName(for: custom)
        } else if config.modelID == "nb-blank" {
            name = l10n.computeBlankNotebookName
        } else {
            name = viewModel.modelSpec(for: config)?.displayName ?? config.modelID
        }
        if config.recipe == .llm {
            let quantText: String
            if config.quantization == .auto {
                let estimate = ComputeVRAMEstimator.estimate(
                    config: config,
                    model: viewModel.modelSpec(for: config),
                    actualMeasuredVRAMGB: viewModel.activeMeasuredVRAMGB
                )
                if let resolved = estimate.breakdown?.selectedQuantization {
                    quantText = resolved.rawValue
                } else {
                    quantText = l10n.computePopQuantAuto
                }
            } else {
                quantText = config.quantization.rawValue
            }
            return "\(name) · \(quantText)"
        }
        return name
    }

    private func modelHelpText(config: ComputeDraftConfig) -> String {
        if let custom = config.customModelRepoID, !custom.isEmpty {
            return "\(custom) · \(l10n.computeHelpModel)"
        }
        return l10n.computeHelpModel
    }

    private func recipeVerb(for recipe: ComputeRecipe) -> String {
        switch recipe {
        case .llm: return l10n.computeSentenceRunLLM
        case .comfyui: return l10n.computeSentenceOpenComfy
        case .notebook: return l10n.computeSentenceOpenNotebook
        }
    }

    private func resolvedShutdownLabel(config: ComputeDraftConfig) -> String {
        if !config.effectiveSaveBeforeShutdown {
            return l10n.computeTokenStopDirect
        }
        return config.recipe == .comfyui ? l10n.computeTokenSaveWorksAndStop : l10n.computeTokenSaveAndStop
    }
}

// MARK: - Interactive Sentence Token Pill

private struct ComputeSentenceTokenPill: View {
    let token: ComputePopoverToken
    let title: String
    let helpText: String
    let visual: ComputeTokenProgressVisual
    let fontSize: CGFloat
    let isInvalid: Bool
    let isFlashing: Bool
    @Bindable var viewModel: ComputeViewModel
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var isHovered = false
    @State private var isPopoverShown = false
    @State private var isClickOpened = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    private var isActivePopover: Bool {
        viewModel.stageUXMachine.popoverPhase.activeToken == token
    }

    var body: some View {
        let isDark = colorScheme == .dark
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)

        GroupContent(
            visual: visual,
            title: title,
            fontSize: fontSize,
            isDark: isDark,
            isInvalid: isInvalid,
            isFlashing: isFlashing,
            isHovered: isHovered || isActivePopover,
            accent: theme.accent,
            shape: shape,
            helpText: helpText
        ) {
            HimalayaHaptics.tap()
            isClickOpened = true
            viewModel.sendUXEvent(.openPopover(token))
        }
        .onHover { hovering in
            isHovered = hovering
            if isActivePopover {
                if hovering {
                    viewModel.sendUXEvent(.pointerEnteredPopoverOrAnchor(token))
                } else if !isClickOpened {
                    viewModel.sendUXEvent(.pointerLeftPopoverAndAnchor)
                }
            }
        }
        .popover(isPresented: $isPopoverShown, arrowEdge: .bottom) {
            ComputeTokenPopoverRouter(
                token: token,
                viewModel: viewModel,
                l10n: l10n
            )
            .onHover { hovering in
                if hovering {
                    viewModel.sendUXEvent(.pointerEnteredPopoverOrAnchor(token))
                } else if !isClickOpened {
                    viewModel.sendUXEvent(.pointerLeftPopoverAndAnchor)
                }
            }
        }
        .onChange(of: isActivePopover) { _, active in
            if active {
                isClickOpened = true
            }
            if isPopoverShown != active {
                isPopoverShown = active
            }
        }
        .onChange(of: isPopoverShown) { _, shown in
            if !shown {
                isClickOpened = false
                if isActivePopover {
                    viewModel.sendUXEvent(.closePopover)
                }
            }
        }
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: visual)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isFlashing)
    }

    @ViewBuilder
    private func GroupContent(
        visual: ComputeTokenProgressVisual,
        title: String,
        fontSize: CGFloat,
        isDark: Bool,
        isInvalid: Bool,
        isFlashing: Bool,
        isHovered: Bool,
        accent: Color,
        shape: RoundedRectangle,
        helpText: String,
        onTap: @escaping () -> Void
    ) -> some View {
        switch visual {
        case .editable:
            let baseAlpha = isDark ? 0.14 : 0.10
            let hoverAlpha = isDark ? 0.20 : 0.16
            let fgColor = isInvalid ? HimalayaColor.statusRed(isDark) : accent
            let bgColor = isInvalid
                ? HimalayaColor.statusRed(isDark).opacity(0.12)
                : accent.opacity(isFlashing ? 0.24 : (isHovered ? hoverAlpha : baseAlpha))

            Button(action: onTap) {
                HStack(spacing: 4) {
                    Text(title)
                        .font(.system(size: fontSize, weight: .semibold))
                        .foregroundStyle(fgColor)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    HimalayaIcon("chevron.down", size: 9)
                        .foregroundStyle(fgColor.opacity(isHovered ? 0.90 : 0.42))
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, 6)
                .frame(height: 30)
                .background(bgColor, in: shape)
                .overlay(
                    HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(HimalayaPressButtonStyle())
            .focusEffectDisabled()
            .focused($isFocused)
            .onChange(of: isFocused) { _, focused in
                isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
            }
            .help(helpText)
            .accessibilityLabel("\(title), \(helpText)")

        case .receipt:
            Text(title)
                .font(.system(size: fontSize, weight: .medium))
                .foregroundStyle(HimalayaColor.textPrimary(isDark))
                .lineLimit(1)
                .truncationMode(.middle)
                .padding(.horizontal, 2)

        case .hotSwappable:
            let baseAlpha = isDark ? 0.13 : 0.09
            let hoverAlpha = isDark ? 0.20 : 0.15
            let pillShape = RoundedRectangle(cornerRadius: 7, style: .continuous)

            Button(action: onTap) {
                HStack(spacing: 4) {
                    Text(title)
                        .font(.system(size: fontSize, weight: .semibold))
                        .foregroundStyle(accent)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    HimalayaIcon("arrow.triangle.2.circlepath", size: 10)
                        .foregroundStyle(accent.opacity(isHovered ? 0.95 : 0.68))
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, 7)
                .frame(height: 26)
                .background(accent.opacity(isHovered ? hoverAlpha : baseAlpha), in: pillShape)
                .overlay(
                    pillShape.strokeBorder(accent.opacity(isHovered ? 0.34 : 0.22), lineWidth: 1)
                )
                .overlay(
                    HimalayaFocusRing(shape: pillShape, isVisible: isKeyboardFocused)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(HimalayaPressButtonStyle())
            .focusEffectDisabled()
            .focused($isFocused)
            .onChange(of: isFocused) { _, focused in
                isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
            }
            .help(helpText)
            .accessibilityLabel("\(title), \(helpText)")

        case .hotSwapping:
            let pillShape = RoundedRectangle(cornerRadius: 7, style: .continuous)
            HStack(spacing: 5) {
                LeadingIndicatorSlot(
                    idleContent: .none,
                    isLoading: true,
                    isConfirmed: false,
                    checkmarkColor: HimalayaColor.statusGreen(isDark),
                    spinnerTint: accent
                )
                Text(title)
                    .font(.system(size: fontSize, weight: .semibold))
                    .foregroundStyle(accent)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .padding(.horizontal, 7)
            .frame(height: 26)
            .background(accent.opacity(isDark ? 0.14 : 0.10), in: pillShape)
            .overlay(
                pillShape.strokeBorder(accent.opacity(0.24), lineWidth: 1)
            )
            .help(helpText)

        case .hotSwapConfirmed:
            let green = HimalayaColor.statusGreen(isDark)
            let pillShape = RoundedRectangle(cornerRadius: 7, style: .continuous)
            HStack(spacing: 4) {
                LeadingIndicatorSlot(
                    idleContent: .none,
                    isLoading: false,
                    isConfirmed: true,
                    checkmarkSize: 11,
                    checkmarkColor: green
                )
                Text(title)
                    .font(.system(size: fontSize, weight: .semibold))
                    .foregroundStyle(green)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .padding(.horizontal, 7)
            .frame(height: 26)
            .background(green.opacity(isDark ? 0.14 : 0.10), in: pillShape)
            .overlay(
                pillShape.strokeBorder(green.opacity(0.28), lineWidth: 1)
            )
            .help(helpText)

        case .pending, .skipped:
            Text(title)
                .font(.system(size: fontSize, weight: .semibold))
                .foregroundStyle(visual == .skipped ? HimalayaColor.textPrimary(isDark) : HimalayaColor.textTertiary(isDark))
                .lineLimit(1)
                .truncationMode(.middle)
                .padding(.horizontal, 3)
                .frame(height: 28)

        case .done:
            HStack(spacing: 4) {
                LeadingIndicatorSlot(
                    idleContent: .none,
                    isLoading: false,
                    isConfirmed: true,
                    checkmarkSize: 11,
                    checkmarkColor: HimalayaColor.statusGreen(isDark)
                )
                Text(title)
                    .font(.system(size: fontSize, weight: .semibold))
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .padding(.horizontal, 3)
            .frame(height: 28)

        case .active(let isWarning):
            let activeColor = isWarning ? HimalayaColor.statusAmber(isDark) : accent
            let bgAlpha = isDark ? 0.14 : 0.10
            HStack(spacing: 4) {
                LeadingIndicatorSlot(
                    idleContent: .none,
                    isLoading: true,
                    isConfirmed: false,
                    checkmarkColor: HimalayaColor.statusGreen(isDark),
                    spinnerTint: activeColor
                )
                Text(title)
                    .font(.system(size: fontSize, weight: .semibold))
                    .foregroundStyle(activeColor)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .padding(.horizontal, 5)
            .frame(height: 28)
            .background(activeColor.opacity(bgAlpha), in: shape)
        }
    }
}

import Foundation
import HimalayaCore
import HimalayaDesign
import SwiftUI

/// Overview Section 3: Responsive 2-column (7:5) / 1-column container pairing the Exploration card
/// (`[离群分布 | 活跃节奏]`) with the Attribution card (`归因 · [项目 | 模型 | 档位 | 客户端]`).
///
/// Strictly driven by `UsageExploreGridLayoutMachine` (`820pt ±7pt` hysteresis deadband) via
/// `.onGeometryChange` — zero `ViewThatFits`, zero bare layout booleans, and zero overflow at `640pt`.
internal struct UsageExploreAttributionGridView: View {
    @Bindable var viewModel: UsageViewModel
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var gridLayout: UsageExploreGridLayoutMachine = .unmeasured
    @State private var measuredWidth: CGFloat = 0
    @State private var exploreHeaderLayout: UsageHeroGridLayoutMachine = .unmeasured
    @State private var attributionHeaderLayout: UsageHeroGridLayoutMachine = .unmeasured

    private static let columnGap: CGFloat = 20

    var body: some View {
        let isDark = colorScheme == .dark

        ZStack(alignment: .topLeading) {
            if gridLayout.isTwoColumn, measuredWidth > Self.columnGap {
                let availableWidth = max(0, measuredWidth - Self.columnGap)
                let leftWidth = floor(availableWidth * 7.0 / 12.0)
                let rightWidth = max(0, availableWidth - leftWidth)

                HStack(alignment: .top, spacing: Self.columnGap) {
                    exploreCard(isDark: isDark)
                        .frame(width: leftWidth, alignment: .topLeading)

                    attributionCard(isDark: isDark)
                        .frame(width: rightWidth, alignment: .topLeading)
                }
            } else {
                VStack(alignment: .leading, spacing: Self.columnGap) {
                    exploreCard(isDark: isDark)
                        .frame(maxWidth: .infinity, alignment: .topLeading)

                    attributionCard(isDark: isDark)
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(
            Color.clear
                .onGeometryChange(for: CGFloat.self) { proxy in
                    proxy.size.width
                } action: { width in
                    guard width.isFinite, width > 0 else { return }
                    let roundedWidth = floor(width)
                    if abs(measuredWidth - roundedWidth) >= 1 {
                        measuredWidth = roundedWidth
                    }
                    let nextLayout = UsageExploreGridLayoutMachine.next(
                        from: gridLayout,
                        width: Double(width)
                    )
                    if gridLayout != nextLayout {
                        gridLayout = nextLayout
                    }
                }
        )
    }

    // MARK: - Left Card: Exploration (`[离群分布 | 活跃节奏]`)

    private func exploreCard(isDark: Bool) -> some View {
        let lensOptions: [HimalayaSegmentedOption<UsageExploreLens>] = [
            HimalayaSegmentedOption(.scatter, title: l10n.usageExploreLensLabel(.scatter)),
            HimalayaSegmentedOption(.activity, title: l10n.usageExploreLensLabel(.activity))
        ]

        return ConcentricCard {
            VStack(alignment: .leading, spacing: 14) {
                exploreHeaderRow(lensOptions: lensOptions)
                    .background(
                        Color.clear
                            .onGeometryChange(for: CGFloat.self) { proxy in
                                proxy.size.width
                            } action: { width in
                                guard width.isFinite, width > 0 else { return }
                                let next = UsageHeroGridLayoutMachine.next(
                                    from: exploreHeaderLayout,
                                    width: Double(width)
                                )
                                if exploreHeaderLayout != next {
                                    exploreHeaderLayout = next
                                }
                            }
                    )

                switch viewModel.exploreLens {
                case .scatter:
                    UsageScatterPlotContentView(viewModel: viewModel, l10n: l10n)
                        .transition(.identity)

                case .activity:
                    UsageActivityHeatmapContentView(
                        viewModel: viewModel,
                        l10n: l10n,
                        showBurnRateBadge: false
                    )
                    .transition(.identity)
                }
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 4)
            .transaction(value: viewModel.exploreLens) { transaction in
                if reduceMotion {
                    transaction.animation = nil
                    transaction.disablesAnimations = true
                }
            }
        }
    }

    @ViewBuilder
    private func exploreHeaderRow(lensOptions: [HimalayaSegmentedOption<UsageExploreLens>]) -> some View {
        let lensControl = HimalayaSegmentedControl(
            options: lensOptions,
            selection: $viewModel.exploreLens
        )

        if exploreHeaderLayout.isTwoByTwo {
            VStack(alignment: .leading, spacing: 8) {
                lensControl
                HStack(spacing: 8) {
                    exploreTrailingControl
                    Spacer(minLength: 0)
                }
            }
        } else {
            HStack(alignment: .center, spacing: 10) {
                lensControl
                Spacer(minLength: 8)
                exploreTrailingControl
            }
        }
    }

    @ViewBuilder
    private var exploreTrailingControl: some View {
        switch viewModel.exploreLens {
        case .scatter:
            if viewModel.hasConversationMetadata {
                let granularityOptions: [HimalayaSegmentedOption<UsageScatterGranularity>] = [
                    HimalayaSegmentedOption(.session, title: l10n.usageScatterBySession),
                    HimalayaSegmentedOption(.request, title: l10n.usageScatterByRequest)
                ]
                HimalayaSegmentedControl(
                    options: granularityOptions,
                    selection: $viewModel.scatterGranularity
                )
            } else {
                // C8 Fail-Closed: lock to per-request when session metadata is offline
                HimalayaBadge(
                    l10n.usageScatterByRequest,
                    tone: .neutral,
                    leading: .symbol("lock")
                )
                .help(l10n.usageScatterMetadataOfflineLockedHint)
            }

        case .activity:
            // C4 Scheme A: Live 5h burn summary (`windowCostUSD == nil` -> `—（未定价）`, `>P90` only when `isAboveP90Cost == true`)
            UsageLive5hBurnPillView(
                burnRateState: viewModel.rolling5hBurnRate,
                burnRateDetail: viewModel.rolling5hBurnRateDetail,
                l10n: l10n
            )
        }
    }

    // MARK: - Right Card: Attribution (`归因 · [项目 | 模型 | 档位 | 客户端]`)

    private func attributionCard(isDark: Bool) -> some View {
        let lensOptions: [HimalayaSegmentedOption<UsageAttributionLens>] = [
            HimalayaSegmentedOption(.workspaces, title: l10n.usageAttributionLensTitle(.workspaces)),
            HimalayaSegmentedOption(.models, title: l10n.usageAttributionLensTitle(.models)),
            HimalayaSegmentedOption(.effortTiers, title: l10n.usageAttributionLensTitle(.effortTiers)),
            HimalayaSegmentedOption(.clientSurfaces, title: l10n.usageAttributionLensTitle(.clientSurfaces))
        ]

        return ConcentricCard {
            VStack(alignment: .leading, spacing: 14) {
                attributionHeaderRow(lensOptions: lensOptions, isDark: isDark)
                    .background(
                        Color.clear
                            .onGeometryChange(for: CGFloat.self) { proxy in
                                proxy.size.width
                            } action: { width in
                                guard width.isFinite, width > 0 else { return }
                                let next = UsageHeroGridLayoutMachine.next(
                                    from: attributionHeaderLayout,
                                    width: Double(width)
                                )
                                if attributionHeaderLayout != next {
                                    attributionHeaderLayout = next
                                }
                            }
                    )

                UsageAttributionPanelContentView(viewModel: viewModel, l10n: l10n)
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 4)
            .transaction(value: viewModel.attributionLens) { transaction in
                transaction.animation = nil
                transaction.disablesAnimations = true
            }
        }
    }

    @ViewBuilder
    private func attributionHeaderRow(
        lensOptions: [HimalayaSegmentedOption<UsageAttributionLens>],
        isDark: Bool
    ) -> some View {
        let titleView = Text(l10n.usageAttributionTitle)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(HimalayaColor.textPrimary(isDark))
            .lineLimit(1)

        let lensControl = HimalayaSegmentedControl(
            options: lensOptions,
            selection: $viewModel.attributionLens
        )

        if attributionHeaderLayout.isTwoByTwo {
            VStack(alignment: .leading, spacing: 8) {
                titleView
                lensControl
            }
        } else {
            HStack(alignment: .center, spacing: 10) {
                titleView
                Spacer(minLength: 8)
                lensControl
            }
        }
    }
}

import Foundation
import HimalayaCore
import HimalayaDesign
import SwiftUI

/// Overview Section 3: Responsive 2-column (7:5) / 1-column container pairing Exploration
/// (`[离群分布 | 活跃节奏]`) with Attribution (`归因 · [项目 | 模型 | 档位 | 客户端]`),
/// strictly driven by `UsageExploreGridLayoutMachine` (`820pt ±7pt` hysteresis deadband).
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
                let avail = max(0, measuredWidth - Self.columnGap)
                let leftW = floor(avail * 7.0 / 12.0)
                HStack(alignment: .top, spacing: Self.columnGap) {
                    exploreCard.frame(width: leftW, alignment: .topLeading)
                    attributionCard(isDark: isDark).frame(width: max(0, avail - leftW), alignment: .topLeading)
                }
            } else {
                VStack(alignment: .leading, spacing: Self.columnGap) {
                    exploreCard.frame(maxWidth: .infinity, alignment: .topLeading)
                    attributionCard(isDark: isDark).frame(maxWidth: .infinity, alignment: .topLeading)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .usageObserveWidth { width in
            let rounded = floor(width)
            if abs(measuredWidth - rounded) >= 1 { measuredWidth = rounded }
            let next = UsageExploreGridLayoutMachine.next(from: gridLayout, width: Double(width))
            if gridLayout != next { gridLayout = next }
        }
    }

    private var exploreCard: some View {
        let lensOptions = [
            HimalayaSegmentedOption(UsageExploreLens.scatter, title: l10n.usageExploreLensLabel(.scatter)),
            HimalayaSegmentedOption(UsageExploreLens.activity, title: l10n.usageExploreLensLabel(.activity))
        ]
        return ConcentricCard {
            VStack(alignment: .leading, spacing: 14) {
                responsiveHeader(isStacked: exploreHeaderLayout.isTwoByTwo) {
                    HimalayaSegmentedControl(options: lensOptions, selection: $viewModel.exploreLens)
                } trailing: {
                    exploreTrailingControl
                }
                .usageObserveWidth { width in
                    let next = UsageHeroGridLayoutMachine.next(from: exploreHeaderLayout, width: Double(width))
                    if exploreHeaderLayout != next { exploreHeaderLayout = next }
                }

                switch viewModel.exploreLens {
                case .scatter: UsageScatterPlotContentView(viewModel: viewModel, l10n: l10n).transition(.identity)
                case .activity: UsageActivityHeatmapContentView(viewModel: viewModel, l10n: l10n, showBurnRateBadge: false).transition(.identity)
                }
            }
            .padding(4)
            .transaction(value: viewModel.exploreLens) { if reduceMotion { $0.animation = nil; $0.disablesAnimations = true } }
        }
    }

    @ViewBuilder
    private var exploreTrailingControl: some View {
        switch viewModel.exploreLens {
        case .scatter:
            if viewModel.hasConversationMetadata {
                HimalayaSegmentedControl(
                    options: [
                        HimalayaSegmentedOption(.session, title: l10n.usageScatterBySession),
                        HimalayaSegmentedOption(.request, title: l10n.usageScatterByRequest)
                    ],
                    selection: $viewModel.scatterGranularity
                )
            } else {
                HimalayaBadge(l10n.usageScatterByRequest, tone: .neutral, leading: .symbol("lock"))
                    .help(l10n.usageScatterMetadataOfflineLockedHint)
            }
        case .activity:
            UsageLive5hBurnPillView(burnRateState: viewModel.rolling5hBurnRate, burnRateDetail: viewModel.rolling5hBurnRateDetail, l10n: l10n)
        }
    }

    private func attributionCard(isDark: Bool) -> some View {
        let lensOptions = [
            HimalayaSegmentedOption(UsageAttributionLens.workspaces, title: l10n.usageAttributionLensTitle(.workspaces)),
            HimalayaSegmentedOption(UsageAttributionLens.models, title: l10n.usageAttributionLensTitle(.models)),
            HimalayaSegmentedOption(UsageAttributionLens.effortTiers, title: l10n.usageAttributionLensTitle(.effortTiers)),
            HimalayaSegmentedOption(UsageAttributionLens.clientSurfaces, title: l10n.usageAttributionLensTitle(.clientSurfaces))
        ]
        return ConcentricCard {
            VStack(alignment: .leading, spacing: 14) {
                responsiveHeader(isStacked: attributionHeaderLayout.isTwoByTwo) {
                    Text(l10n.usageAttributionTitle).font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(HimalayaColor.textPrimary(isDark)).lineLimit(1)
                } trailing: {
                    HimalayaSegmentedControl(options: lensOptions, selection: $viewModel.attributionLens)
                }
                .usageObserveWidth { width in
                    let next = UsageHeroGridLayoutMachine.next(from: attributionHeaderLayout, width: Double(width))
                    if attributionHeaderLayout != next { attributionHeaderLayout = next }
                }
                UsageAttributionPanelContentView(viewModel: viewModel, l10n: l10n)
            }
            .padding(4)
            .transaction(value: viewModel.attributionLens) { $0.animation = nil; $0.disablesAnimations = true }
        }
    }

    @ViewBuilder
    private func responsiveHeader<L: View, T: View>(
        isStacked: Bool, @ViewBuilder leading: () -> L, @ViewBuilder trailing: () -> T
    ) -> some View {
        if isStacked {
            VStack(alignment: .leading, spacing: 8) { leading(); HStack(spacing: 8) { trailing(); Spacer(minLength: 0) } }
        } else {
            HStack(alignment: .center, spacing: 10) { leading(); Spacer(minLength: 8); trailing() }
        }
    }
}

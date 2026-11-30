import Foundation
import Testing
import HimalayaDesign

@Suite("Design System Height Ladder & Visual/Hit-Target Separation Contracts")
struct DesignSystemContractTests {

    @Test("Authoritative 34pt control height ladder tokens match specification")
    func verifyHeightTokens() {
        #expect(HimalayaControlHeight.standard == 34)
        #expect(HimalayaControlHeight.hero == 40)
        #expect(HimalayaControlHeight.badge == 24)
        #expect(HimalayaControlHeight.rowMin == 48)
        #expect(HimalayaHitTarget.minimum == 44)
        #expect(HimalayaPrimaryButtonSize.standard.visualHeight == 34)
        #expect(HimalayaPrimaryButtonSize.hero.visualHeight == 40)
    }

    @Test("Concentric card radius satisfies outerRadius == innerRadius + padding")
    func verifyConcentricRadius() {
        #expect(HimalayaRadius.cardInner == 8)
        #expect(HimalayaRadius.cardPadding == 12)
        #expect(HimalayaRadius.cardOuter == HimalayaRadius.cardInner + HimalayaRadius.cardPadding)
    }

    @Test("All motion durations stay strictly under 250ms")
    func verifyMotionDurations() {
        #expect(HimalayaMotion.pressDuration < 0.25)
        #expect(HimalayaMotion.fastDuration < 0.25)
        #expect(HimalayaMotion.standardDuration < 0.25)
    }

    @Test("Custom vector marks conform to Equatable for deterministic SwiftUI diffing")
    @MainActor
    func verifyMarkEquatableConformance() {
        let p1 = ProxyModuleMark(size: 16, isSelected: true)
        let p2 = ProxyModuleMark(size: 16, isSelected: true)
        let p3 = ProxyModuleMark(size: 16, isSelected: false)
        #expect(p1 == p2)
        #expect(p1 != p3)

        let a1 = AntigravityModuleMark(size: 16, isSelected: true)
        let a2 = AntigravityModuleMark(size: 16, isSelected: true)
        #expect(a1 == a2)

        let m1 = HimalayaPeakMark(style: .micro, size: 20)
        let m2 = HimalayaPeakMark(style: .micro, size: 20)
        #expect(m1 == m2)
    }

    @Test("Components.swift enforces strict visual-height before background/overlay and 44pt hit target after")
    func verifyModifierOrderingRegressionGuard() throws {
        let testFile = URL(fileURLWithPath: #filePath)
        let repoRoot = testFile
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let componentsURL = repoRoot.appendingPathComponent("Sources/HimalayaDesign/Components/Components.swift")
        let source = try String(contentsOf: componentsURL, encoding: .utf8)

        // 1. Forbidden offscreen Core Image filter on pressed states
        #expect(!source.contains(".brightness("), "Never use .brightness() on interactive press states")

        // 2. StatusPill must use Capsule(style: .circular)
        #expect(source.contains("Capsule(style: .circular)"))

        // 3. HimalayaMenuButton must suppress double chevron
        #expect(source.contains(".menuStyle(.button)"))
        #expect(source.contains(".menuIndicator(.hidden)"))

        // 4. Delayed loading spinner 150ms anti-flicker gate
        #expect(source.contains(".milliseconds(150)"))

        // 5. Verify in every interactive component struct that `.frame(height:` precedes `.background(`
        //    and `.frame(minHeight: HimalayaHitTarget.minimum)` appears AFTER `.overlay(`!
        let interactiveStructs = [
            "struct HimalayaPrimaryButton",
            "struct HimalayaSecondaryButton",
            "struct QuickFillPillButton",
            "struct HimalayaSegmentedControl",
            "struct HimalayaMenuButton",
            "struct HimalayaInputChromeModifier",
            "struct StatusPill",
            "struct HimalayaIconButton"
        ]

        for marker in interactiveStructs {
            guard let startRange = source.range(of: marker) else {
                Issue.record("Missing expected component: \(marker)")
                continue
            }
            let tail = source[startRange.lowerBound...]
            let nextStructRange = tail.dropFirst(marker.count).range(of: "\npublic struct ")
            let block = String(nextStructRange.map { tail[..<$0.lowerBound] } ?? tail)

            let frameHeightIdx = block.range(of: ".frame(height:")?.lowerBound
                ?? block.range(of: "height: HimalayaControlHeight.standard")?.lowerBound
            let bgIdx = block.range(of: ".background(")?.lowerBound
            let overlayIdx = block.range(of: ".overlay(")?.lowerBound
            let hitTargetIdx = block.range(of: "minHeight: HimalayaHitTarget.minimum")?.lowerBound

            #expect(frameHeightIdx != nil, "\(marker) missing explicit visual height")
            #expect(bgIdx != nil, "\(marker) missing .background")
            #expect(overlayIdx != nil, "\(marker) missing .overlay")
            #expect(hitTargetIdx != nil, "\(marker) missing 44pt invisible hit target")

            if let fh = frameHeightIdx, let bg = bgIdx, let ov = overlayIdx, let ht = hitTargetIdx {
                #expect(fh < bg, "\(marker): visual height MUST precede .background")
                #expect(bg < ov, "\(marker): .background MUST precede .overlay")
                #expect(ov < ht, "\(marker): 44pt hit target MUST follow .overlay to prevent visual bloat")
            }
        }
    }
}

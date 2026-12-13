import AppKit
import Foundation
import SwiftUI
import Testing
import HimalayaCore
import HimalayaDesign
@testable import HimalayaFeatures

@Suite("Design System Height Ladder, DisplayLink Safety & Visual/Hit-Target Separation Contracts")
struct DesignSystemContractTests {

    private var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func swiftFiles(in directory: URL) throws -> [URL] {
        let entries = try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )
        let result = entries
            .filter { $0.pathExtension == "swift" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        #expect(!result.isEmpty, "Anti-false-green: expected Swift files in \(directory.path)")
        return result
    }

    private func swiftFilesRecursively(in directory: URL) throws -> [URL] {
        let resolvedDir = directory.resolvingSymlinksInPath()
        let enumerator = FileManager.default.enumerator(
            at: resolvedDir,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        )
        var result: [URL] = []
        while let url = enumerator?.nextObject() as? URL {
            if url.pathExtension == "swift" {
                result.append(url)
            }
        }
        let sorted = result.sorted { $0.path < $1.path }
        #expect(!sorted.isEmpty, "Anti-false-green: expected Swift files recursively under \(directory.path)")
        return sorted
    }

    private func nonCommentLines(in source: String) -> [(lineNumber: Int, text: String)] {
        source.components(separatedBy: .newlines).enumerated().compactMap { index, line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("//") || trimmed.hasPrefix("/*") || trimmed.hasPrefix("*") {
                return nil
            }
            return (index + 1, line)
        }
    }

    /// Extracts a complete Swift type declaration block starting at `marker` using real brace-depth
    /// balancing (skipping `//` line comments, nested `/* */` block comments, and string literals)
    /// so nested `private enum` / `struct` declarations inside a struct never truncate the block.
    private func structBlock(named marker: String, in source: String) -> String? {
        guard let startRange = source.range(of: marker) else {
            return nil
        }

        let chars = Array(source[startRange.lowerBound...])
        var idx = marker.count
        var braceDepth = 0
        var hasOpenedBrace = false
        var blockCommentDepth = 0
        var inLineComment = false
        var inString = false
        var inMultilineString = false
        var escapeNext = false

        while idx < chars.count {
            let ch = chars[idx]
            let next: Character? = (idx + 1 < chars.count) ? chars[idx + 1] : nil
            let next2: Character? = (idx + 2 < chars.count) ? chars[idx + 2] : nil

            if inLineComment {
                if ch == "\n" {
                    inLineComment = false
                }
                idx += 1
                continue
            }

            if blockCommentDepth > 0 {
                if ch == "/" && next == "*" {
                    blockCommentDepth += 1
                    idx += 2
                    continue
                }
                if ch == "*" && next == "/" {
                    blockCommentDepth -= 1
                    idx += 2
                    continue
                }
                idx += 1
                continue
            }

            if inMultilineString {
                if escapeNext {
                    escapeNext = false
                    idx += 1
                    continue
                }
                if ch == "\\" {
                    escapeNext = true
                    idx += 1
                    continue
                }
                if ch == "\"" && next == "\"" && next2 == "\"" {
                    inMultilineString = false
                    idx += 3
                    continue
                }
                idx += 1
                continue
            }

            if inString {
                if escapeNext {
                    escapeNext = false
                    idx += 1
                    continue
                }
                if ch == "\\" {
                    escapeNext = true
                    idx += 1
                    continue
                }
                if ch == "\"" {
                    inString = false
                }
                idx += 1
                continue
            }

            if ch == "/" && next == "/" {
                inLineComment = true
                idx += 2
                continue
            }
            if ch == "/" && next == "*" {
                blockCommentDepth = 1
                idx += 2
                continue
            }
            if ch == "\"" && next == "\"" && next2 == "\"" {
                inMultilineString = true
                idx += 3
                continue
            }
            if ch == "\"" {
                inString = true
                idx += 1
                continue
            }

            if ch == "{" {
                braceDepth += 1
                hasOpenedBrace = true
            } else if ch == "}" && hasOpenedBrace {
                braceDepth -= 1
                if braceDepth == 0 {
                    return String(chars[0...idx])
                }
            }
            idx += 1
        }

        return nil
    }

    @Test("Authoritative 34pt control height ladder tokens match specification")
    func verifyHeightTokens() {
        #expect(HimalayaControlHeight.standard == 34)
        #expect(HimalayaControlHeight.hero == 40)
        #expect(HimalayaControlHeight.badge == 24)
        #expect(HimalayaControlHeight.rowMin == 48)
        #expect(HimalayaHitTarget.minimum == 44)
        #expect(HimalayaPrimaryButtonSize.standard.visualHeight == 34)
        #expect(HimalayaPrimaryButtonSize.hero.visualHeight == 40)
        #expect(LeadingIndicatorSlot.slotSize == 14)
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

    @Test("Custom vector marks and segmented options conform to Equatable/Sendable for deterministic SwiftUI diffing")
    @MainActor
    func verifyMarkAndOptionEquatableConformance() {
        let p1 = ProxyModuleMark(size: 16, isSelected: true)
        let p2 = ProxyModuleMark(size: 16, isSelected: true)
        let p3 = ProxyModuleMark(size: 16, isSelected: false)
        #expect(p1 == p2)
        #expect(p1 != p3)

        let a1 = AntigravityModuleMark(size: 16, isSelected: true)
        let a2 = AntigravityModuleMark(size: 16, isSelected: true)
        let a3 = AntigravityModuleMark(size: 16, isSelected: false)
        let a4 = AntigravityModuleMark(size: 48, isSelected: true, useBrandGradient: true)
        #expect(a1 == a2)
        #expect(a1 != a3)
        #expect(a1 != a4)
        let _: any Sendable = a4
        #expect(AntigravityArchShape() == AntigravityArchShape())
        let _: any Sendable = AntigravityArchShape()

        let cli1 = AntigravityCLIMark(size: 44, useBrandGradient: true)
        let cli2 = AntigravityCLIMark(size: 44, useBrandGradient: true)
        let cli3 = AntigravityCLIMark(size: 44, useBrandGradient: false)
        #expect(cli1 == cli2)
        #expect(cli1 != cli3)
        let _: any Sendable = cli1
        #expect(AntigravityTerminalShape() == AntigravityTerminalShape())
        let _: any Sendable = AntigravityTerminalShape()

        let l1 = LogsModuleMark(size: 16, isSelected: true)
        let l2 = LogsModuleMark(size: 16, isSelected: true)
        let l3 = LogsModuleMark(size: 16, isSelected: false)
        #expect(l1 == l2)
        #expect(l1 != l3)
        let _: any Sendable = l1

        let u1 = UsageModuleMark(size: 16, isSelected: true)
        let u2 = UsageModuleMark(size: 16, isSelected: true)
        let u3 = UsageModuleMark(size: 16, isSelected: false)
        #expect(u1 == u2)
        #expect(u1 != u3)
        let _: any Sendable = u1
        let us1 = UsageModuleMarkShape()
        let us2 = UsageModuleMarkShape()
        #expect(us1 == us2)
        let _: any Sendable = us1

        let c1 = ComputeModuleMark(size: 16, isSelected: true)
        let c2 = ComputeModuleMark(size: 16, isSelected: true)
        let c3 = ComputeModuleMark(size: 16, isSelected: false)
        #expect(c1 == c2)
        #expect(c1 != c3)
        let _: any Sendable = c1
        #expect(ComputeChipFrameShape() == ComputeChipFrameShape())
        let _: any Sendable = ComputeChipFrameShape()

        let m1 = HimalayaPeakMark(style: .micro, size: 20)
        let m2 = HimalayaPeakMark(style: .micro, size: 20)
        let m3 = HimalayaPeakMark(style: .watermark, size: 20)
        #expect(m1 == m2)
        #expect(m1 != m3)

        let w1 = HimalayaWordmark(fontSize: 15)
        let w2 = HimalayaWordmark(fontSize: 15)
        #expect(w1 == w2)

        let opt1 = HimalayaSegmentedOption("a", title: "Alpha")
        let opt2 = HimalayaSegmentedOption("a", title: "Alpha")
        let opt3 = HimalayaSegmentedOption("b", title: "Beta")
        #expect(opt1 == opt2)
        #expect(opt1 != opt3)
        #expect(opt1.id == "a")
    }

    @Test("New backward-compatible layout parameters (fullWidth, compact) and LeadingIndicatorSlot initialize cleanly")
    @MainActor
    func verifyExtendedPublicAPIs() {
        let primaryFull = HimalayaPrimaryButton("Launch", systemImage: "play.fill", fullWidth: true) {}
        #expect(primaryFull.fullWidth)

        let primaryDefault = HimalayaPrimaryButton("Save") {}
        #expect(!primaryDefault.fullWidth)

        let secondaryFull = HimalayaSecondaryButton("Open", systemImage: "macwindow", fullWidth: true) {}
        #expect(secondaryFull.fullWidth)

        let iconDefault = HimalayaIconButton(systemImage: "arrow.triangle.2.circlepath", helpText: "Check") {}
        #expect(!iconDefault.isLoading)
        #expect(!iconDefault.isConfirmed)
        #expect(!iconDefault.isDisabled)

        let iconBusy = HimalayaIconButton(
            systemImage: "arrow.triangle.2.circlepath",
            helpText: "Check",
            isLoading: true,
            isDisabled: true
        ) {}
        #expect(iconBusy.isLoading)
        #expect(!iconBusy.isConfirmed)
        #expect(iconBusy.isDisabled)

        let compactPill = StatusPill(tone: .green, text: "2081 · Ready", compact: true)
        #expect(compactPill.compact)

        let standardPill = StatusPill(tone: .neutral, text: "2081 · Stopped")
        #expect(!standardPill.compact)

        let slot = LeadingIndicatorSlot(
            idleContent: .dot(color: .green, diameter: 7),
            isLoading: false,
            isConfirmed: false,
            checkmarkColor: .green
        )
        #expect(slot.idleContent == .dot(color: .green, diameter: 7))
    }

    @Test("PopoverTriggerState state machine resolves hover/click conflicts deterministically")
    func verifyPopoverTriggerStateMachine() {
        // Idle transitions
        #expect(PopoverTriggerState.next(from: .idle, on: .hoverChanged(true)) == .hoverPresented)
        #expect(PopoverTriggerState.next(from: .idle, on: .hoverChanged(false)) == .idle)
        #expect(PopoverTriggerState.next(from: .idle, on: .clickToggled) == .pinnedByClick)
        #expect(PopoverTriggerState.next(from: .idle, on: .popoverDismissed) == .idle)

        // Hover-presented transitions
        #expect(PopoverTriggerState.next(from: .hoverPresented, on: .hoverChanged(true)) == .hoverPresented)
        #expect(PopoverTriggerState.next(from: .hoverPresented, on: .hoverChanged(false)) == .idle)
        #expect(PopoverTriggerState.next(from: .hoverPresented, on: .clickToggled) == .pinnedByClick)
        #expect(PopoverTriggerState.next(from: .hoverPresented, on: .popoverDismissed) == .idle)

        // Pinned-by-click MUST ignore hover exit
        #expect(PopoverTriggerState.next(from: .pinnedByClick, on: .hoverChanged(false)) == .pinnedByClick)
        #expect(PopoverTriggerState.next(from: .pinnedByClick, on: .hoverChanged(true)) == .pinnedByClick)
        #expect(PopoverTriggerState.next(from: .pinnedByClick, on: .clickToggled) == .idle)
        #expect(PopoverTriggerState.next(from: .pinnedByClick, on: .popoverDismissed) == .idle)

        // Writable isPresented KeyPath projection (zero Binding(get:set:))
        var state: PopoverTriggerState = .idle
        #expect(!state.isPresented)
        state.handle(.clickToggled)
        #expect(state == .pinnedByClick)
        #expect(state.isPresented)
        state.handle(.hoverChanged(false))
        #expect(state == .pinnedByClick)
        state.isPresented = false
        #expect(state == .idle)
    }

    @Test("Sources/HimalayaDesign/Marks uses pure nonisolated Shapes with zero Canvas closures")
    func verifyMarksZeroCanvasAndPureShape() throws {
        let marksDir = repoRoot.appendingPathComponent("Sources/HimalayaDesign/Marks")
        let files = try swiftFiles(in: marksDir)
        let names = Set(files.map(\.lastPathComponent))

        #expect(names.contains("HimalayaPeakMark.swift"))
        #expect(names.contains("ProxyModuleMark.swift"))
        #expect(names.contains("AntigravityModuleMark.swift"))
        #expect(names.contains("LogsModuleMark.swift"))
        #expect(names.contains("UsageModuleMark.swift"))
        #expect(names.contains("ComputeModuleMark.swift"))

        for file in files {
            let source = try String(contentsOf: file, encoding: .utf8)
            let name = file.lastPathComponent
            #expect(!source.contains("Canvas {"), "\(name) must not use Canvas { (DisplayLink SIGTRAP hazard)")
            #expect(!source.contains("Canvas("), "\(name) must not use Canvas( (DisplayLink SIGTRAP hazard)")
            #expect(source.contains(": Shape"), "\(name) must render using pure SwiftUI Shape types")
            #expect(source.contains("nonisolated func path(in"), "\(name) Shape.path(in:) must be explicitly nonisolated")
        }
    }

    @Test("Sources/HimalayaDesign/Components enforces modular split, 34pt modifier order, 150ms gate, and DisplayLink safety")
    func verifyComponentsDirectoryContractsAndModifierOrdering() throws {
        let componentsDir = repoRoot.appendingPathComponent("Sources/HimalayaDesign/Components")
        let files = try swiftFiles(in: componentsDir)
        let filesByName = Dictionary(uniqueKeysWithValues: files.map { ($0.lastPathComponent, $0) })

        // Monolith must remain deleted
        #expect(filesByName["Components.swift"] == nil, "Legacy 901-line Components.swift must remain split")

        let expectedFiles = [
            "HimalayaHaptics.swift",
            "LeadingIndicatorSlot.swift",
            "ConcentricCard.swift",
            "HimalayaButtons.swift",
            "HimalayaSegmentedControl.swift",
            "HimalayaStatusPill.swift",
            "HimalayaFormRows.swift",
            "FeatureExplainerPopover.swift",
            "HimalayaScrollView.swift",
            "HimalayaPageScaffold.swift",
            "HimalayaBadge.swift",
            "HimalayaSheetChrome.swift",
            "HimalayaStateViews.swift",
            "HimalayaToast.swift"
        ]
        for expected in expectedFiles {
            #expect(filesByName[expected] != nil, "Missing expected modular component file: \(expected)")
        }

        var sourcesByName: [String: String] = [:]
        for (name, url) in filesByName {
            let source = try String(contentsOf: url, encoding: .utf8)
            sourcesByName[name] = source

            // Global invariants across every component file
            #expect(!source.contains(".brightness("), "\(name): never use .brightness() on interactive press states")
            #expect(!source.contains("Binding("), "\(name): never construct inline Binding(get:set:) in views")
            #expect(!source.contains("Group {"), "\(name): avoid redundant Group wrappers")
            #expect(!source.contains("Canvas {"), "\(name): avoid Canvas closures")
        }

        // Targeted design-system invariants
        let statusPillSource = try #require(sourcesByName["HimalayaStatusPill.swift"])
        #expect(statusPillSource.contains("Capsule(style: .circular)"))
        #expect(statusPillSource.contains("LeadingIndicatorSlot("))
        #expect(statusPillSource.contains("compact: Bool = false"))

        let buttonsSource = try #require(sourcesByName["HimalayaButtons.swift"])
        #expect(buttonsSource.contains(".menuStyle(.button)"))
        #expect(buttonsSource.contains(".menuIndicator(.hidden)"))
        #expect(buttonsSource.contains("LeadingIndicatorSlot("))
        #expect(buttonsSource.contains("fullWidth: Bool = false"))

        let slotSource = try #require(sourcesByName["LeadingIndicatorSlot.swift"])
        #expect(slotSource.contains(".milliseconds(150)"))
        #expect(slotSource.contains("slotSize: CGFloat = 14"))

        let segmentedSource = try #require(sourcesByName["HimalayaSegmentedControl.swift"])
        #expect(
            segmentedSource.contains("ForEach(options) { @Sendable"),
            "HimalayaSegmentedControl must annotate ForEach closure @Sendable to eliminate DisplayLink SIGTRAP"
        )
        #expect(segmentedSource.contains("HimalayaControlHeight.standard"))

        let popoverSource = try #require(sourcesByName["FeatureExplainerPopover.swift"])
        #expect(popoverSource.contains("enum PopoverTriggerState"))
        #expect(popoverSource.contains("case pinnedByClick"))

        // Strict modifier ordering across EVERY interactive control struct:
        // visual height -> .background -> .overlay -> 44pt invisible hit target
        let interactiveTargets: [(file: String, marker: String)] = [
            ("HimalayaButtons.swift", "public struct HimalayaPrimaryButton"),
            ("HimalayaButtons.swift", "public struct HimalayaSecondaryButton"),
            ("HimalayaButtons.swift", "public struct QuickFillPillButton"),
            ("HimalayaButtons.swift", "public struct HimalayaIconButton"),
            ("HimalayaButtons.swift", "public struct HimalayaMenuButton"),
            ("HimalayaButtons.swift", "public struct HimalayaIconMenuButton"),
            ("HimalayaButtons.swift", "public struct HimalayaDestructiveButton"),
            ("HimalayaStatusPill.swift", "private struct StatusPillContent"),
            ("HimalayaFormRows.swift", "public struct HimalayaInputChromeModifier"),
            ("HimalayaSegmentedControl.swift", "private struct SegmentOptionButton")
        ]

        for target in interactiveTargets {
            guard let source = sourcesByName[target.file],
                  let block = structBlock(named: target.marker, in: source) else {
                Issue.record("Missing expected component \(target.marker) in \(target.file)")
                continue
            }

            let frameHeightIdx = block.range(of: ".frame(height:")?.lowerBound
                ?? block.range(of: "height: HimalayaControlHeight.standard")?.lowerBound
            let bgIdx = block.range(of: ".background(")?.lowerBound
            let overlayIdx = block.range(of: ".overlay(")?.lowerBound
            let hitTargetIdx = block.range(of: "minHeight: HimalayaHitTarget.minimum")?.lowerBound

            #expect(frameHeightIdx != nil, "\(target.marker) missing explicit visual height")
            #expect(bgIdx != nil, "\(target.marker) missing .background")
            #expect(overlayIdx != nil, "\(target.marker) missing .overlay")
            #expect(hitTargetIdx != nil, "\(target.marker) missing 44pt invisible hit target")

            if let fh = frameHeightIdx, let bg = bgIdx, let ov = overlayIdx, let ht = hitTargetIdx {
                #expect(fh < bg, "\(target.marker): visual height MUST precede .background")
                #expect(bg < ov, "\(target.marker): .background MUST precede .overlay")
                #expect(ov < ht, "\(target.marker): 44pt hit target MUST follow .overlay to prevent visual bloat")
            }
        }
    }

    @Test("HimalayaScrollView fulfills overlay scroller design-system contract")
    func verifyDesignSystemScrollViewContract() throws {
        let scrollFile = repoRoot
            .appendingPathComponent("Sources/HimalayaDesign/Components/HimalayaScrollView.swift")
        let source = try String(contentsOf: scrollFile, encoding: .utf8)

        #expect(source.contains("public enum HimalayaScrollIndicatorMode: Sendable, Equatable"))
        #expect(source.contains("public enum HimalayaOverlayScroller"))
        #expect(source.contains("public static func enforce(on scrollView: NSScrollView, hidden: Bool = false)"))
        #expect(source.contains("public struct HimalayaScrollView<Content: View>: View"))
        #expect(source.contains("func himalayaOverlayScrollers(hidden: Bool = false) -> some View"))
        #expect(source.contains("override func hitTest(_ point: NSPoint) -> NSView?"))
        #expect(source.contains("preferredScrollerStyleDidChangeNotification"))
        #expect(source.contains("viewWillMove(toWindow"))
        #expect(source.contains("deinit"))
        #expect(source.contains("DispatchQueue.main.async"))
    }

    @Test("HimalayaOverlayScroller enforces overlay style and survives preferredScrollerStyleDidChangeNotification")
    @MainActor
    func verifyOverlayScrollerEnforcerPreventsLegacyGutter() {
        let directScrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 320, height: 240))
        directScrollView.hasVerticalScroller = true
        directScrollView.hasHorizontalScroller = true
        directScrollView.scrollerStyle = .legacy
        directScrollView.autohidesScrollers = false
        directScrollView.drawsBackground = true
        directScrollView.verticalScroller?.scrollerStyle = .legacy
        directScrollView.horizontalScroller?.scrollerStyle = .legacy

        HimalayaOverlayScroller.enforce(on: directScrollView)

        #expect(directScrollView.scrollerStyle == .overlay)
        #expect(directScrollView.autohidesScrollers)
        #expect(!directScrollView.drawsBackground)
        if let vScroller = directScrollView.verticalScroller {
            #expect(vScroller.scrollerStyle == .overlay)
        }
        if let hScroller = directScrollView.horizontalScroller {
            #expect(hScroller.scrollerStyle == .overlay)
        }

        HimalayaOverlayScroller.enforce(on: directScrollView, hidden: true)
        #expect(!directScrollView.hasVerticalScroller)
        #expect(!directScrollView.hasHorizontalScroller)

        let hostedScrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 320, height: 240))
        hostedScrollView.hasVerticalScroller = true
        hostedScrollView.scrollerStyle = .legacy
        hostedScrollView.autohidesScrollers = false
        hostedScrollView.drawsBackground = true

        let documentView = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 800))
        hostedScrollView.documentView = documentView

        let enforcer = HimalayaOverlayScroller.makeEnforcerView(hidden: false)
        documentView.addSubview(enforcer)

        #expect(enforcer.hitTest(NSPoint(x: 1, y: 1)) == nil)
        #expect(hostedScrollView.scrollerStyle == .overlay)
        #expect(hostedScrollView.autohidesScrollers)
        #expect(!hostedScrollView.drawsBackground)

        // Simulate AppKit resetting style back to .legacy when an external mouse is attached
        hostedScrollView.scrollerStyle = .legacy
        hostedScrollView.autohidesScrollers = false
        hostedScrollView.drawsBackground = true

        NotificationCenter.default.post(
            name: NSScroller.preferredScrollerStyleDidChangeNotification,
            object: nil
        )

        #expect(hostedScrollView.scrollerStyle == .overlay)
        #expect(hostedScrollView.autohidesScrollers)
        #expect(!hostedScrollView.drawsBackground)

        // Verify observer unregisters cleanly on detach
        enforcer.removeFromSuperview()
        hostedScrollView.scrollerStyle = .legacy
        NotificationCenter.default.post(
            name: NSScroller.preferredScrollerStyleDidChangeNotification,
            object: nil
        )
        #expect(hostedScrollView.scrollerStyle == .legacy)

        // Verify sibling-subtree enforcement (covers .background(enforcer) on TextEditor)
        let siblingContainer = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 240))
        let textEditorScrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 320, height: 240))
        textEditorScrollView.hasVerticalScroller = true
        textEditorScrollView.scrollerStyle = .legacy
        textEditorScrollView.autohidesScrollers = false
        textEditorScrollView.drawsBackground = true
        siblingContainer.addSubview(textEditorScrollView)

        let siblingEnforcer = HimalayaOverlayScroller.makeEnforcerView(hidden: false)
        siblingContainer.addSubview(siblingEnforcer)

        #expect(textEditorScrollView.scrollerStyle == .overlay)
        #expect(textEditorScrollView.autohidesScrollers)
        #expect(!textEditorScrollView.drawsBackground)
    }

    @Test("HimalayaOverlayScroller .siblingFirst crosses nested PlatformViewHost wrappers and rescans deferred layout")
    @MainActor
    func verifySiblingFirstAcrossNestedPlatformHostsAndDeferredRescan() async throws {
        // 1. Nested PlatformViewHost-style wrapper hierarchy with an unrelated sibling NSScrollView
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 360))

        let unrelatedScrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 420, height: 100))
        unrelatedScrollView.hasVerticalScroller = true
        unrelatedScrollView.scrollerStyle = .legacy
        unrelatedScrollView.autohidesScrollers = false
        unrelatedScrollView.drawsBackground = true
        root.addSubview(unrelatedScrollView)

        let pairHost = NSView(frame: NSRect(x: 0, y: 120, width: 420, height: 220))
        root.addSubview(pairHost)

        // TextEditor branch nested two PlatformViewHost-like wrappers deep
        let editorOuterHost = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 220))
        let editorInnerHost = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 220))
        let targetScrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 420, height: 220))
        targetScrollView.hasVerticalScroller = true
        targetScrollView.scrollerStyle = .legacy
        targetScrollView.autohidesScrollers = false
        targetScrollView.drawsBackground = true
        editorInnerHost.addSubview(targetScrollView)
        editorOuterHost.addSubview(editorInnerHost)
        pairHost.addSubview(editorOuterHost)

        // Enforcer branch also nested two PlatformViewHost-like wrappers deep
        let enforcerOuterHost = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 220))
        let enforcerInnerHost = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 220))
        let nestedEnforcer = HimalayaOverlayScroller.makeEnforcerView(hidden: false, strategy: .siblingFirst)
        nestedEnforcer.frame = NSRect(x: 0, y: 0, width: 420, height: 220)
        enforcerInnerHost.addSubview(nestedEnforcer)
        enforcerOuterHost.addSubview(enforcerInnerHost)
        pairHost.addSubview(enforcerOuterHost)

        // Trigger enforcement now that both branches are attached
        nestedEnforcer.layout()

        #expect(targetScrollView.scrollerStyle == .overlay)
        #expect(targetScrollView.autohidesScrollers)
        #expect(!targetScrollView.drawsBackground)
        #expect(unrelatedScrollView.scrollerStyle == .legacy)

        // 2. Deferred attachment & .zero initial container size -> 50ms idempotent rescan enforces overlay
        let deferredPair = NSView(frame: .zero)
        let deferredEnforcerHost = NSView(frame: .zero)
        let deferredEnforcer = HimalayaOverlayScroller.makeEnforcerView(hidden: false, strategy: .siblingFirst)
        deferredEnforcerHost.addSubview(deferredEnforcer)
        deferredPair.addSubview(deferredEnforcerHost)

        // Simulate SwiftUI laying out frames and mounting the TextEditor PlatformViewHost asynchronously
        let deferredEditorHost = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
        let deferredScrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
        deferredScrollView.hasVerticalScroller = true
        deferredScrollView.scrollerStyle = .legacy
        deferredScrollView.autohidesScrollers = false
        deferredScrollView.drawsBackground = true
        deferredEditorHost.addSubview(deferredScrollView)

        deferredPair.frame = NSRect(x: 0, y: 0, width: 320, height: 180)
        deferredEnforcerHost.frame = NSRect(x: 0, y: 0, width: 320, height: 180)
        deferredEnforcer.frame = NSRect(x: 0, y: 0, width: 320, height: 180)
        deferredPair.addSubview(deferredEditorHost)

        try await Task.sleep(for: .milliseconds(100))

        #expect(deferredScrollView.scrollerStyle == .overlay)
        #expect(deferredScrollView.autohidesScrollers)
        #expect(!deferredScrollView.drawsBackground)
    }

    @Test("Sources/HimalayaApp contains zero raw SwiftUI ScrollView usages")
    func verifyAppContainsZeroRawScrollViews() throws {
        let appRoot = repoRoot.appendingPathComponent("Sources/HimalayaApp")
        let enumerator = FileManager.default.enumerator(
            at: appRoot,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        )
        var swiftFileURLs: [URL] = []
        while let url = enumerator?.nextObject() as? URL {
            if url.pathExtension == "swift" {
                swiftFileURLs.append(url)
            }
        }
        #expect(!swiftFileURLs.isEmpty, "Expected Swift files under Sources/HimalayaApp")

        let rawScrollViewPattern = try NSRegularExpression(pattern: #"(?<![A-Za-z0-9_])ScrollView\s*[({]"#)
        var violations: [String] = []

        for fileURL in swiftFileURLs.sorted(by: { $0.path < $1.path }) {
            let source = try String(contentsOf: fileURL, encoding: .utf8)
            let relativePath = fileURL.path.replacingOccurrences(of: repoRoot.path + "/", with: "")
            let lines = source.components(separatedBy: .newlines)

            for (index, line) in lines.enumerated() {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("//") || trimmed.hasPrefix("/*") || trimmed.hasPrefix("*") {
                    continue
                }
                let nsRange = NSRange(line.startIndex..<line.endIndex, in: line)
                if rawScrollViewPattern.firstMatch(in: line, range: nsRange) != nil {
                    violations.append("\(relativePath):\(index + 1): \(trimmed)")
                }
            }
        }

        #expect(
            violations.isEmpty,
            "Raw SwiftUI ScrollView is forbidden in Sources/HimalayaApp/** (use HimalayaScrollView): \(violations.joined(separator: "; "))"
        )
    }

    @Test("AppShellView uses opaque shellDivider and backs root HStack with opaque canvas")
    func verifyShellDividerIsOpaqueAndBacked() throws {
        let lightDivider = NSColor(HimalayaColor.shellDivider(false))
        let darkDivider = NSColor(HimalayaColor.shellDivider(true))
        #expect(lightDivider.alphaComponent == 1.0)
        #expect(darkDivider.alphaComponent == 1.0)

        let appShellFile = repoRoot.appendingPathComponent("Sources/HimalayaApp/Shell/AppShellView.swift")
        let source = try String(contentsOf: appShellFile, encoding: .utf8)

        #expect(
            source.contains("HimalayaColor.shellDivider("),
            "AppShellView must use opaque HimalayaColor.shellDivider(_:) for the sidebar/canvas divider"
        )
        #expect(
            !source.contains("HimalayaColor.borderSubtle("),
            "AppShellView must not use translucent HimalayaColor.borderSubtle(_:) for bare dividers"
        )

        let bodyMarker = "public var body: some View {"
        let bodyStart = try #require(source.range(of: bodyMarker)?.upperBound)
        let bodyTail = String(source[bodyStart...])

        let canvasMatches = bodyTail.components(separatedBy: ".background(HimalayaColor.canvas(isDark))").count - 1
        #expect(
            canvasMatches >= 2,
            "AppShellView must back both the right stage and the root HStack with .background(HimalayaColor.canvas(isDark))"
        )

        let frameMarker = ".frame(minWidth: 640, minHeight: 560)"
        let frameRange = try #require(bodyTail.range(of: frameMarker))
        let windowStart = bodyTail.index(frameRange.lowerBound, offsetBy: -80, limitedBy: bodyTail.startIndex) ?? bodyTail.startIndex
        let windowEnd = bodyTail.index(frameRange.upperBound, offsetBy: 120, limitedBy: bodyTail.endIndex) ?? bodyTail.endIndex
        let aroundRootModifiers = String(bodyTail[windowStart..<windowEnd])
        #expect(
            aroundRootModifiers.contains(".background(HimalayaColor.canvas(isDark))"),
            "Root HStack in AppShellView must have .background(HimalayaColor.canvas(isDark))"
        )

        let chromeFile = repoRoot.appendingPathComponent("Sources/HimalayaApp/Shell/WindowChromeConfigurator.swift")
        let chromeSource = try String(contentsOf: chromeFile, encoding: .utf8)
        #expect(chromeSource.contains("public static func syncAppearance("))

        let rootViewFile = repoRoot.appendingPathComponent("Sources/HimalayaApp/App/MainWorkspaceRootView.swift")
        let rootViewSource = try String(contentsOf: rootViewFile, encoding: .utf8)
        #expect(rootViewSource.contains("appearance: preferencesController.appearance"))
    }

    private func extractShellMetric(_ name: String, in source: String) throws -> Double {
        let pattern = #"public static let "# + NSRegularExpression.escapedPattern(for: name) + #":\s*CGFloat\s*=\s*([0-9]+(?:\.[0-9]+)?)"#
        let regex = try NSRegularExpression(pattern: pattern)
        let range = NSRange(source.startIndex..<source.endIndex, in: source)
        let match = try #require(
            regex.firstMatch(in: source, range: range),
            "Missing AppShellMetrics.\(name) numeric constant in AppShellView.swift"
        )
        let valueRange = try #require(Range(match.range(at: 1), in: source))
        return try #require(Double(source[valueRange]))
    }

    @Test("Persistent collapsed icon rail contract blocks 0pt hiding, divider erasure, and icon center drift")
    func verifyPersistentCollapsedIconRailContract() throws {
        let appShellFile = repoRoot.appendingPathComponent("Sources/HimalayaApp/Shell/AppShellView.swift")
        let appShellSource = try String(contentsOf: appShellFile, encoding: .utf8)

        let expandedRailWidth = try extractShellMetric("expandedRailWidth", in: appShellSource)
        let collapsedRailWidth = try extractShellMetric("collapsedRailWidth", in: appShellSource)
        let trafficLightClearance = try extractShellMetric("trafficLightClearance", in: appShellSource)
        let railOuterPadding = try extractShellMetric("railOuterPadding", in: appShellSource)
        let navItemHorizontalPadding = try extractShellMetric("navItemHorizontalPadding", in: appShellSource)
        let navIconSlotSize = try extractShellMetric("navIconSlotSize", in: appShellSource)
        let brandMarkLeadingPadding = try extractShellMetric("brandMarkLeadingPadding", in: appShellSource)
        let brandMarkSlotSize = try extractShellMetric("brandMarkSlotSize", in: appShellSource)

        // Collapsed rail must be strictly positive, >= traffic-light safe zone, and narrower than expanded rail
        #expect(collapsedRailWidth > 0, "collapsedRailWidth must remain > 0 (persistent icon rail)")
        #expect(
            collapsedRailWidth >= trafficLightClearance,
            "collapsedRailWidth (\(collapsedRailWidth)) must be >= trafficLightClearance (\(trafficLightClearance)) so the 1px divider never cuts across traffic lights"
        )
        #expect(
            collapsedRailWidth < expandedRailWidth,
            "collapsedRailWidth (\(collapsedRailWidth)) must be narrower than expandedRailWidth (\(expandedRailWidth))"
        )

        // Zero horizontal jump invariant: icon and brand mark centers locked to collapsedRailWidth / 2
        let expectedCenter = collapsedRailWidth / 2.0
        let navIconCenter = railOuterPadding + navItemHorizontalPadding + (navIconSlotSize / 2.0)
        let brandMarkCenter = brandMarkLeadingPadding + (brandMarkSlotSize / 2.0)
        #expect(
            abs(navIconCenter - expectedCenter) < 0.01,
            "Sidebar nav icon center (\(navIconCenter)) must lock to collapsed rail center (\(expectedCenter))"
        )
        #expect(
            abs(brandMarkCenter - expectedCenter) < 0.01,
            "Brand mark center (\(brandMarkCenter)) must lock to collapsed rail center (\(expectedCenter))"
        )

        // AppShellView must NEVER collapse or hide the 1px full-height shell divider
        #expect(
            !appShellSource.contains("width: isCollapsed ? 0"),
            "AppShellView must never collapse the 1px shell divider to width 0"
        )
        #expect(
            !appShellSource.contains(".opacity(isCollapsed ? 0 : 1)"),
            "AppShellView must never hide the 1px shell divider when collapsed"
        )
        #expect(
            appShellSource.contains(".frame(width: 1)"),
            "AppShellView must render a persistent 1px full-height divider"
        )

        // SidebarRailView must NEVER hide or disable the rail when collapsed
        let sidebarRailFile = repoRoot.appendingPathComponent("Sources/HimalayaApp/Shell/SidebarRailView.swift")
        let sidebarRailSource = try String(contentsOf: sidebarRailFile, encoding: .utf8)

        let forbiddenRailPatterns = [
            "width: isCollapsed ? 0",
            "width: collapsed ? 0",
            ".opacity(isCollapsed ? 0 : 1)",
            ".opacity(collapsed ? 0 : 1)",
            ".allowsHitTesting(!isCollapsed)",
            ".allowsHitTesting(!collapsed)",
            ".accessibilityHidden(isCollapsed)",
            ".accessibilityHidden(collapsed)"
        ]
        for pattern in forbiddenRailPatterns {
            #expect(
                !sidebarRailSource.contains(pattern),
                "SidebarRailView must never hide/disable the collapsed icon rail with `\(pattern)`"
            )
        }
        #expect(sidebarRailSource.contains("AppShellMetrics.collapsedRailWidth"))
        #expect(sidebarRailSource.contains("ForEach(primaryModules) { @Sendable"))
        #expect(sidebarRailSource.contains(#".accessibilityIdentifier("sidebar.rail")"#))

        // SidebarNavItem must preserve DisplayLink nonisolated init, strict 34pt->bg->overlay->44pt order, and tooltip/a11y
        let navItemFile = repoRoot.appendingPathComponent("Sources/HimalayaApp/Shell/SidebarNavItem.swift")
        let navItemSource = try String(contentsOf: navItemFile, encoding: .utf8)
        let navItemBlock = try #require(structBlock(named: "struct SidebarNavItem", in: navItemSource))

        #expect(navItemBlock.contains("nonisolated init("), "SidebarNavItem must keep nonisolated init for DisplayLink safety")
        #expect(navItemBlock.contains(".help(title)"), "SidebarNavItem must expose tooltip in collapsed icon rail")
        #expect(navItemBlock.contains(#".accessibilityIdentifier("sidebar.nav.\(module.id.rawValue)")"#))

        let fh = try #require(navItemBlock.range(of: "height: HimalayaControlHeight.standard")?.lowerBound)
        let bg = try #require(navItemBlock.range(of: ".background(")?.lowerBound)
        let ov = try #require(navItemBlock.range(of: ".overlay(")?.lowerBound)
        let ht = try #require(navItemBlock.range(of: "minHeight: HimalayaHitTarget.minimum")?.lowerBound)
        #expect(fh < bg, "SidebarNavItem: 34pt visual height MUST precede .background")
        #expect(bg < ov, "SidebarNavItem: .background MUST precede .overlay")
        #expect(ov < ht, "SidebarNavItem: 44pt hit target MUST follow .overlay")
    }

    @Test("Proxy Hub Sentinel enforces 3-section separated workspace, categorized target catalog, route path, sheet config, and zero legacy telemetry card")
    func verifyProxyHubPlanAContract() throws {
        let proxyDir = repoRoot.appendingPathComponent("Sources/HimalayaApp/Features/Proxy")
        let moduleSource = try String(contentsOf: proxyDir.appendingPathComponent("ProxyHubModuleView.swift"), encoding: .utf8)
        let aiCardSource = try String(contentsOf: proxyDir.appendingPathComponent("ProxyAIServicesCardView.swift"), encoding: .utf8)
        let routeSource = try String(contentsOf: proxyDir.appendingPathComponent("ProxyRoutePathView.swift"), encoding: .utf8)
        let leakCardSource = try String(contentsOf: proxyDir.appendingPathComponent("ProxyLeakSentinelCardView.swift"), encoding: .utf8)
        let chartSource = try String(contentsOf: proxyDir.appendingPathComponent("ProxyLatencyTrendChartView.swift"), encoding: .utf8)
        let catalogSheetSource = try String(contentsOf: proxyDir.appendingPathComponent("ProbeTargetCatalogSheet.swift"), encoding: .utf8)
        let configSheetSource = try String(contentsOf: proxyDir.appendingPathComponent("ProxyConfigSheet.swift"), encoding: .utf8)
        let externalSource = try String(contentsOf: proxyDir.appendingPathComponent("ProxyHubExternalCard.swift"), encoding: .utf8)
        let leadingSlotSource = try String(
            contentsOf: repoRoot.appendingPathComponent("Sources/HimalayaDesign/Components/LeadingIndicatorSlot.swift"),
            encoding: .utf8
        )

        // Legacy managed sing-box & legacy 2-row telemetry card must remain deleted
        let legacySingBoxCards = proxyDir.appendingPathComponent("ProxyHubSingBoxCards.swift")
        #expect(!FileManager.default.fileExists(atPath: legacySingBoxCards.path), "Legacy ProxyHubSingBoxCards.swift must remain deleted")
        let legacyTelemetryCard = proxyDir.appendingPathComponent("ProxyTelemetryCardView.swift")
        #expect(!FileManager.default.fileExists(atPath: legacyTelemetryCard.path), "Legacy ProxyTelemetryCardView.swift must remain deleted")

        // 1. Separated 3-section Sentinel workspace (Connectivity / Route Path / Leak Security) + progressive-disclosure sheets
        #expect(moduleSource.contains("HimalayaPageScaffold("), "ProxyHubModuleView must adopt HimalayaPageScaffold")
        #expect(moduleSource.contains("pinnedSubheader:"), "ProxyHubModuleView must separate Connectivity / Route Path / Leak Security via pinnedSubheader")
        #expect(!moduleSource.contains("StatusPill("), "ProxyHubModuleView must not render StatusPill")
        #expect(!moduleSource.contains("ProxySourceDeckView("), "ProxyHubModuleView must not retain legacy ProxySourceDeckView")
        #expect(!moduleSource.contains("singBoxStatus"), "ProxyHubModuleView must not reference removed singBoxStatus")
        #expect(moduleSource.contains("ProxyAIServicesCardView("), "ProxyHubModuleView must render ProxyAIServicesCardView")
        #expect(moduleSource.contains("ProxyRoutePathView("), "ProxyHubModuleView must render ProxyRoutePathView")
        #expect(moduleSource.contains("ProxyLeakSentinelCardView("), "ProxyHubModuleView must render ProxyLeakSentinelCardView")
        #expect(moduleSource.contains("ProxyConfigSheet("), "ProxyHubModuleView must present ProxyConfigSheet")
        #expect(!moduleSource.contains("ProxyCadenceMenuButton"), "ProxyHubModuleView must move auto-probe cadence out of the Proxy page header into Settings")
        #expect(moduleSource.contains("ProbeTargetCatalogSheet("), "ProxyHubModuleView must present ProbeTargetCatalogSheet")
        #expect(configSheetSource.contains("HimalayaSheetChrome("), "ProxyConfigSheet must adopt HimalayaSheetChrome")
        #expect(configSheetSource.contains("ProxyHubExternalCard("), "ProxyConfigSheet must reuse ProxyHubExternalCard")
        #expect(!externalSource.contains("DisclosureGroup("), "ProxyHubExternalCard must use full-row clickable toggle instead of macOS DisclosureGroup")
        #expect(catalogSheetSource.contains("HimalayaSheetChrome("), "ProbeTargetCatalogSheet must adopt HimalayaSheetChrome")

        // 2. Shared ProbingRevealPhase (taskID-keyed 150ms anti-flicker gate) exported by HimalayaDesign and consumed by ProxyHubModuleView
        #expect(leadingSlotSource.contains("public enum ProbingRevealPhase"), "LeadingIndicatorSlot.swift must export ProbingRevealPhase")
        #expect(leadingSlotSource.contains("case waiting(taskID: UInt64)"), "ProbingRevealPhase must key waiting state by taskID")
        #expect(leadingSlotSource.contains("case revealed(taskID: UInt64)"), "ProbingRevealPhase must key revealed state by taskID")
        #expect(ProbingRevealPhase.revealed(taskID: 7).isRevealed(for: 7))
        #expect(!ProbingRevealPhase.revealed(taskID: 7).isRevealed(for: 8))
        #expect(!ProbingRevealPhase.waiting(taskID: 7).isRevealed(for: 7))
        #expect(!ProbingRevealPhase.hidden.isRevealed(for: 1))

        #expect(!moduleSource.contains("enum ProbingRevealPhase"), "ProxyHubModuleView must consume HimalayaDesign.ProbingRevealPhase instead of duplicating it")
        #expect(moduleSource.contains("ProbingRevealPhase"), "ProxyHubModuleView must consume ProbingRevealPhase")
        #expect(moduleSource.contains("LeadingIndicatorSlot("), "SentinelSweepActionButton must host spinner inside fixed 14x14pt LeadingIndicatorSlot")
        #expect(moduleSource.contains(".milliseconds(150)"))
        #expect(!moduleSource.contains("Binding("), "ProxyHubModuleView must not construct inline Binding(get:set:)")
        #expect(!aiCardSource.contains("Canvas {") && !aiCardSource.contains("Canvas("), "ProxyAIServicesCardView must not use Canvas")
        #expect(!routeSource.contains("Canvas {") && !routeSource.contains("Canvas("), "ProxyRoutePathView must not use Canvas")
        #expect(!leakCardSource.contains("Canvas {") && !leakCardSource.contains("Canvas("), "ProxyLeakSentinelCardView must not use Canvas")
        #expect(!chartSource.contains("Canvas {") && !chartSource.contains("Canvas("), "ProxyLatencyTrendChartView must not use Canvas")
        #expect(chartSource.contains("nonisolated func path(in"), "ProxyLatencyTrendChartView Shapes must be nonisolated")
        #expect(chartSource.contains("SentinelStaticLatencyPlotLayer"), "ProxyLatencyTrendChartView must isolate static Bezier plot layer from hover overlay")
        #expect(chartSource.contains("SentinelChartHoverOverlayLayer"), "ProxyLatencyTrendChartView must render crosshair inside dedicated hover overlay")
        #expect(chartSource.contains("rightAnnotationGutterWidth"), "ProxyLatencyTrendChartView must reserve dedicated right gutter so P95 label never collides with curve")
        #expect(aiCardSource.contains("sentinel.connectivitySnapshot"), "ProxyAIServicesCardView must read equality-guarded connectivitySnapshot")
        #expect(aiCardSource.contains("RidgelineHeroStageView"), "ProxyAIServicesCardView must render Ridgeline Hero")
        #expect(aiCardSource.contains("LazyVStack("), "ProxyAIServicesCardView must virtualize node ledger rows with LazyVStack")
        #expect(aiCardSource.contains("HimalayaHelpPopoverTrigger("), "ProxyAIServicesCardView must use HimalayaHelpPopoverTrigger for progressive disclosure")
        #expect(aiCardSource.contains(".equatable()"), "ProxyAIServicesCardView must apply .equatable() on isolated Ridgeline subtrees")
        let aiCardCode = nonCommentLines(in: aiCardSource).map(\.text).joined(separator: "\n")
        let aiCardRootBlock = try #require(
            structBlock(named: "internal struct ProxyAIServicesCardView", in: aiCardSource),
            "Anti-false-green: ProxyAIServicesCardView struct must exist"
        )
        #expect(
            aiCardRootBlock.contains("ConcentricCard {"),
            "ProxyAIServicesCardView must wrap Hero + Latency Trend Chart together inside a unified ConcentricCard"
        )
        #expect(
            aiCardCode.components(separatedBy: "ConcentricCard {").count - 1 == 2,
            "ProxyAIServicesCardView must have strictly 2 ConcentricCards (Hero+Chart card + Node Ledger card)"
        )
        #expect(!aiCardCode.contains("hasMeasuredWidth"), "ProxyAIServicesCardView must use explicit RidgelineLayoutTier.unmeasured instead of implicit hasMeasuredWidth bool")
        #expect(aiCardCode.contains("case unmeasured"), "RidgelineLayoutTier must include explicit .unmeasured case")
        #expect(aiCardRootBlock.contains(".onDisappear") && aiCardRootBlock.contains("confirmTasks.removeAll()"), "ProxyAIServicesCardView must cancel and clean up confirmTasks on disappear")

        // Gate single-flight fallback & stale-debounce recovery invariants
        let vmSource = try String(contentsOf: proxyDir.appendingPathComponent("ProxyHubViewModel.swift"), encoding: .utf8)
        let vmExtSource = try String(contentsOf: proxyDir.appendingPathComponent("ProxyHubViewModel+External.swift"), encoding: .utf8)
        #expect(vmSource.contains("if Task.isCancelled {\n            return Self.cancelledHealthReport()"), "probeForGate must only return cancelled report when outer Task.isCancelled is true")
        #expect(vmSource.contains("func resumeCommittedProbeIfStale()"), "ProxyHubViewModel must expose stale-recovery helper for invalid-draft rollbacks")
        let staleResumeCount = vmExtSource.components(separatedBy: "resumeCommittedProbeIfStale()").count - 1
        #expect(staleResumeCount == 4, "handleHostFieldChange, commitMixedPort, commitSocksOnlyPort, and commitSplitPort must all invoke resumeCommittedProbeIfStale() before equality early-return")

        let probeButtonBlock = try #require(structBlock(named: "private struct SentinelSweepActionButton", in: moduleSource))
        #expect(probeButtonBlock.contains("HimalayaPressButtonStyle()"))
        #expect(probeButtonBlock.contains(".focusEffectDisabled()"))
        let fh = try #require(probeButtonBlock.range(of: ".frame(height:")?.lowerBound)
        let bg = try #require(probeButtonBlock.range(of: ".background(")?.lowerBound)
        let ov = try #require(probeButtonBlock.range(of: ".overlay(")?.lowerBound)
        let ht = try #require(probeButtonBlock.range(of: "minHeight: HimalayaHitTarget.minimum")?.lowerBound)
        #expect(fh < bg, "SentinelSweepActionButton: visual height MUST precede .background")
        #expect(bg < ov, "SentinelSweepActionButton: .background MUST precede .overlay")
        #expect(ov < ht, "SentinelSweepActionButton: 44pt hit target MUST follow .overlay")

        // 3. External card: zero duplicate status footer / protocol badges, zero probeMode row, zero split-port green dots
        #expect(!externalSource.contains("ExternalProbeFooterView"), "ProxyHubExternalCard must not render duplicate bottom probe status footer")
        #expect(!externalSource.contains("ExternalProbeStatusStripView"), "ProxyHubExternalCard must not duplicate probe status strip")
        #expect(!externalSource.contains("ExternalProtocolBadge"), "ProxyHubExternalCard must not duplicate protocol badges")
        #expect(!externalSource.contains("StatusPill("), "ProxyHubExternalCard must not render StatusPill")
        #expect(externalSource.contains("viewModel.portMode == .mixed"), "ProxyHubExternalCard must support mixed/split port switching")
        #expect(!externalSource.contains("ExternalProbeModeRowView"), "ProxyHubExternalCard must remove manual/auto Check Mode row")
        #expect(!externalSource.contains("probeMode"), "ProxyHubExternalCard must not reference removed probeMode")
        #expect(externalSource.contains("HimalayaFieldWidth.host"), "Host input must use HimalayaFieldWidth.host token")
        #expect(externalSource.contains("HimalayaFieldWidth.port"), "Port input must use HimalayaFieldWidth.port token")

        let splitPortBlock = try #require(structBlock(named: "private struct SplitPortRowView", in: externalSource))
        #expect(!splitPortBlock.contains("Circle()"), "SplitPortRowView must not render per-port green status dots")
    }

    @Test("Usage module enforces HimalayaPageScaffold, DisplayLink safety, strict modifier ordering, and zero raw patterns")
    func verifyUsageModuleDesignContract() throws {
        let usageDir = repoRoot.appendingPathComponent("Sources/HimalayaApp/Features/Usage")
        let usageFiles = try swiftFiles(in: usageDir)
        let usageFilesByName = Dictionary(uniqueKeysWithValues: usageFiles.map { ($0.lastPathComponent, $0) })

        let expectedUsageFiles = [
            "UsageAtelierPrimitives.swift",
            "UsageModuleView.swift",
            "UsageRootHeaderControls.swift",
            "UsageOverviewHeroSection.swift",
            "UsageExploreAttributionGridView.swift",
            "UsageTrendChartView.swift",
            "UsageCostAnatomyView.swift",
            "UsageScatterPlotView.swift",
            "UsageActivityHeatmapView.swift",
            "UsageWorkspacesView.swift",
            "UsageSessionsView.swift",
            "UsageRequestTableView.swift",
            "UsageSessionDetailPageView.swift",
            "UsageRequestDetailSheet.swift",
            "UsageViewModel.swift"
        ]
        #expect(usageFiles.count >= expectedUsageFiles.count, "Anti-false-green: expected >= \(expectedUsageFiles.count) Usage Swift files")
        for expected in expectedUsageFiles {
            #expect(usageFilesByName[expected] != nil, "Missing expected modular Usage file: \(expected)")
        }

        var usageSources: [String: String] = [:]
        let rawScrollViewPattern = try NSRegularExpression(pattern: #"(?<![A-Za-z0-9_])ScrollView\s*[({]"#)
        let viewThatFitsPattern = try NSRegularExpression(pattern: #"\bViewThatFits\b"#)
        var nonisolatedShapeWitnesses = 0
        var sendableForEachWitnesses = 0

        for (name, fileURL) in usageFilesByName {
            let source = try String(contentsOf: fileURL, encoding: .utf8)
            #expect(!source.isEmpty, "Anti-false-green: \(name) must be non-empty")
            usageSources[name] = source

            let codeLines = nonCommentLines(in: source)
            let codeOnly = codeLines.map(\.text).joined(separator: "\n")

            // Global DisplayLink, zero-ICU, and design invariants across EVERY Usage file
            #expect(!codeOnly.contains("Canvas {"), "\(name) must not use Canvas { (DisplayLink SIGTRAP hazard)")
            #expect(!codeOnly.contains("Canvas("), "\(name) must not use Canvas( (DisplayLink SIGTRAP hazard)")
            #expect(!codeOnly.contains("Group {"), "\(name) must avoid redundant Group wrappers")
            #expect(!codeOnly.contains(".brightness("), "\(name) must never use .brightness(")
            #expect(!codeOnly.contains("Binding("), "\(name) must never construct inline Binding(get:set:)")
            #expect(!codeOnly.contains("NumberFormatter"), "\(name) must use pure-Swift zero-ICU formatting without NumberFormatter")
            #expect(!codeOnly.contains("DateFormatter"), "\(name) must use pure-Swift zero-ICU date formatting without DateFormatter")
            #expect(!codeOnly.contains("isCompactHeroMode"), "\(name) must eliminate legacy 250pt CLS isCompactHeroMode")
            #expect(!codeOnly.contains("UsageTokenBreakdownState"), "\(name) must not retain legacy UsageTokenBreakdownState")

            for (lineNumber, line) in codeLines {
                let nsRange = NSRange(line.startIndex..<line.endIndex, in: line)
                #expect(
                    rawScrollViewPattern.firstMatch(in: line, range: nsRange) == nil,
                    "\(name):\(lineNumber) must use HimalayaScrollView instead of raw ScrollView"
                )
                #expect(
                    viewThatFitsPattern.firstMatch(in: line, range: nsRange) == nil,
                    "\(name):\(lineNumber) must use deterministic .onGeometryChange instead of ViewThatFits"
                )
            }

            if codeOnly.contains("nonisolated func path(in") {
                nonisolatedShapeWitnesses += 1
            }
            if codeOnly.contains("{ @Sendable") {
                sendableForEachWitnesses += 1
            }
        }
        #expect(nonisolatedShapeWitnesses >= 5, "Anti-false-green: expected >= 5 Usage chart/anatomy files with nonisolated Shape.path(in:)")
        #expect(sendableForEachWitnesses >= 8, "Anti-false-green: expected >= 8 Usage UI files with @Sendable ForEach closures")

        let primitivesSource = try #require(usageSources["UsageAtelierPrimitives.swift"])
        let viewSource = try #require(usageSources["UsageModuleView.swift"])
        let headerControlsSource = try #require(usageSources["UsageRootHeaderControls.swift"])
        let overviewHeroSource = try #require(usageSources["UsageOverviewHeroSection.swift"])
        let exploreGridSource = try #require(usageSources["UsageExploreAttributionGridView.swift"])
        let scatterSource = try #require(usageSources["UsageScatterPlotView.swift"])
        let heatmapSource = try #require(usageSources["UsageActivityHeatmapView.swift"])
        let workspacesSource = try #require(usageSources["UsageWorkspacesView.swift"])
        let sessionsSource = try #require(usageSources["UsageSessionsView.swift"])
        let reqTableSource = try #require(usageSources["UsageRequestTableView.swift"])
        let sessionDetailSource = try #require(usageSources["UsageSessionDetailPageView.swift"])
        let reqSheetSource = try #require(usageSources["UsageRequestDetailSheet.swift"])
        let vmSource = try #require(usageSources["UsageViewModel.swift"])

        // Synchronized Atelier architecture contracts across UsageModuleView & split header controls
        #expect(viewSource.contains("HimalayaPageScaffold("), "UsageModuleView must adopt HimalayaPageScaffold")
        #expect(viewSource.contains("WorkspaceModuleIconView(moduleID: .usage"), "UsageModuleView must render unified WorkspaceModuleIconView")
        #expect(headerControlsSource.contains("HimalayaHelpPopoverTrigger("), "UsageRootHeaderControls must use unified HimalayaHelpPopoverTrigger")
        #expect(viewSource.contains("UsageHeaderMethodologyHelpTrigger("), "UsageModuleView must mount UsageHeaderMethodologyHelpTrigger")
        #expect(viewSource.contains("HimalayaPermissionGuideView("), "UsageModuleView must preserve FDA permission guide")
        #expect(viewSource.contains("HimalayaErrorCardView("), "UsageModuleView must use standard HimalayaErrorCardView")
        #expect(headerControlsSource.contains("HimalayaScrollView(.horizontal, indicators: .hidden)"), "UsageRootHeaderControls active scope chips strip must use HimalayaScrollView")
        #expect(headerControlsSource.contains("ProbingRevealPhase"), "UsageHeaderCancelableButton must gate async spinner with ProbingRevealPhase")
        #expect(headerControlsSource.contains("LeadingIndicatorSlot("), "UsageRootHeaderControls must use fixed 14pt LeadingIndicatorSlot")
        #expect(headerControlsSource.contains("viewModel.cancelActiveScan()"), "UsageRootHeaderControls must wire viewModel.cancelActiveScan()")
        #expect(headerControlsSource.contains("viewModel.cancelActivePricingRefresh()"), "UsageRootHeaderControls must wire viewModel.cancelActivePricingRefresh()")
        #expect(headerControlsSource.contains("viewModel.customDateDraft"), "UsageRootHeaderControls must bind custom date popover to UsageCustomDateDraftMachine")

        // DisplayLink nonisolated init & LazyVStack virtualization across split attribution/session rows
        let nonisolatedRowTargets: [(file: String, marker: String)] = [
            ("UsageWorkspacesView.swift", "private struct UsageAttributionCompactRowView"),
            ("UsageSessionsView.swift", "private struct UsageSessionTreeNodeView"),
            ("UsageSessionDetailPageView.swift", "private struct UsageSessionTopStepRowView")
        ]
        for target in nonisolatedRowTargets {
            let src = try #require(usageSources[target.file])
            let block = try #require(structBlock(named: target.marker, in: src), "Missing \(target.marker) in \(target.file)")
            #expect(block.contains("nonisolated init("), "\(target.marker) in \(target.file) must declare nonisolated init for DisplayLink safety")
        }

        // Shared UsageAtelierInteractiveButton & UsageCompactSegmentedBar must uphold DisplayLink nonisolated init,
        // visualHeight -> .background -> .overlay -> minHitHeight ordering, focus-ring pairing, and @Sendable ForEach
        let sharedBtnBlock = try #require(
            structBlock(named: "internal struct UsageAtelierInteractiveButton", in: primitivesSource),
            "Missing UsageAtelierInteractiveButton in UsageAtelierPrimitives.swift"
        )
        #expect(sharedBtnBlock.contains("nonisolated init("), "UsageAtelierInteractiveButton must declare nonisolated init")
        let sbfh = try #require(sharedBtnBlock.range(of: ".frame(height: visualHeight)")?.lowerBound)
        let sbbg = try #require(sharedBtnBlock.range(of: ".background(")?.lowerBound)
        let sbov = try #require(sharedBtnBlock.range(of: ".overlay(")?.lowerBound)
        let sbht = try #require(sharedBtnBlock.range(of: ".frame(minHeight: minHitHeight)")?.lowerBound)
        #expect(sbfh < sbbg && sbbg < sbov && sbov < sbht, "UsageAtelierInteractiveButton must preserve height -> background -> overlay -> minHitHeight order")
        #expect(sharedBtnBlock.contains("HimalayaPressButtonStyle()"))
        #expect(sharedBtnBlock.contains(".focusEffectDisabled()"))
        #expect(sharedBtnBlock.contains("HimalayaFocusRing("))
        #expect(sharedBtnBlock.contains("accessibilityReduceMotion"))

        let sharedSegBlock = try #require(
            structBlock(named: "internal struct UsageCompactSegmentedBar", in: primitivesSource),
            "Missing UsageCompactSegmentedBar in UsageAtelierPrimitives.swift"
        )
        #expect(sharedSegBlock.contains("ForEach(options) { @Sendable"), "UsageCompactSegmentedBar must annotate ForEach @Sendable")
        #expect(sharedSegBlock.contains("UsageAtelierInteractiveButton("), "UsageCompactSegmentedBar must delegate segment buttons to UsageAtelierInteractiveButton")
        // Strict 34pt -> .background -> .overlay -> 44pt modifier ordering + focus ring pairing on split interactive controls
        let interactiveTargets: [(file: String, marker: String)] = [
            ("UsageRootHeaderControls.swift", "internal struct UsagePricingStatusPopoverTrigger"),
            ("UsageRootHeaderControls.swift", "internal struct UsageHeaderCancelableButton"),
            ("UsageModuleView.swift", "private struct UsageSessionSortMenuButton"),
            ("UsageRequestTableView.swift", "private struct UsageHeatmapDrillReturnButton")
        ]
        for target in interactiveTargets {
            let src = try #require(usageSources[target.file])
            let block = try #require(structBlock(named: target.marker, in: src), "Missing \(target.marker) in \(target.file)")
            let fh = try #require(block.range(of: "height: HimalayaControlHeight.standard")?.lowerBound)
            let bg = try #require(block.range(of: ".background(")?.lowerBound)
            let ov = try #require(block.range(of: ".overlay(")?.lowerBound)
            let ht = try #require(block.range(of: "minHeight: HimalayaHitTarget.minimum")?.lowerBound)
            #expect(fh < bg, "\(target.marker): 34pt visual height MUST precede .background")
            #expect(bg < ov, "\(target.marker): .background MUST precede .overlay")
            #expect(ov < ht, "\(target.marker): 44pt hit target MUST follow .overlay")
            #expect(block.contains(".focusEffectDisabled()"), "\(target.marker): must disable default focus ring")
            #expect(block.contains("HimalayaFocusRing("), "\(target.marker): must pair with HimalayaFocusRing")
        }

        // ViewModel must drive lifecycles through explicit state machines (no loose isLoading/hasError/isReady flags)
        let requiredVMMachines = [
            "UsageTelemetryMachine",
            "PricingCatalogMachine",
            "UsageNavigationMachine",
            "UsageExportMachine",
            "UsageCustomDateDraftMachine",
            "UsageDebouncedSearchMachine",
            "UsageHitstopConfirmationMachine"
        ]
        for machine in requiredVMMachines {
            #expect(vmSource.contains(machine), "UsageViewModel must wire explicit \(machine)")
        }
        #expect(!vmSource.contains("var isLoading"))
        #expect(!vmSource.contains("var hasError"))
        #expect(!vmSource.contains("var isReady"))

        // Performance & window-isolation cache contracts
        #expect(vmSource.contains("@ObservationIgnored private var rowSnapshotCache"), "UsageViewModel must memoize row snapshots in an @ObservationIgnored cache")
        #expect(vmSource.contains("public private(set) var rowDataRevision: UInt64"), "UsageViewModel must expose a narrow rowDataRevision tracker")
        #expect(vmSource.contains("public func rowSnapshots(l10n: L10n) -> [UsageModelRowSnapshot]"))
        for cacheStruct in ["struct RowSnapshotCacheKey", "struct RequestQueryCacheKey", "struct PresetSnapshotCacheEntry", "struct TrendSeriesCacheEntry"] {
            #expect(vmSource.contains(cacheStruct), "UsageViewModel must preserve window-keyed cache guard `\(cacheStruct)`")
        }

        let rootBlock = try #require(structBlock(named: "public struct UsageModuleView", in: viewSource))
        let forbiddenRootReads = [
            "viewModel.snapshot",
            "viewModel.sortedModels",
            "viewModel.sortKey",
            "viewModel.selectedTimeRange",
            "viewModel.activeScanTaskID",
            "viewModel.isScanning",
            "viewModel.isScanConfirmed",
            "viewModel.localizedScanErrorBanner",
            "buildRowSnapshots("
        ]
        for forbidden in forbiddenRootReads {
            #expect(
                !rootBlock.contains(forbidden),
                "UsageModuleView root body must stay @Observable-isolated and never read `\(forbidden)`"
            )
        }
        #expect(rootBlock.contains("HimalayaPageScaffold("))
        #expect(rootBlock.contains("WorkspaceModuleIconView(moduleID: .usage"))
        #expect(rootBlock.contains("UsageQuietTimeRangeStrip("))
        #expect(rootBlock.contains(".headerCenter {\n            UsageHeaderTabSwitcher("))
        #expect(rootBlock.contains(".headerStatus {\n            UsageHeaderMethodologyHelpTrigger(l10n: l10n)"))
        #expect(rootBlock.contains(".headerUtilities {\n            UsagePricingStatusPopoverTrigger("))
        #expect(rootBlock.contains("UsageActiveTabBodyContainerView("))
        #expect(rootBlock.contains("UsageScanErrorCardContainerView("))
        #expect(rootBlock.contains("viewModel.handleEscape()"))
        #expect(rootBlock.contains("viewModel.handleTabShortcut("))

        // Overview, Explore/Attribution 820pt±7pt grid, Virtualized Attribution/Sessions, and Zero-Loss 5-Card Details
        #expect(viewSource.contains("UsageOverviewHeroSection("))
        #expect(viewSource.contains("UsageTrendChartView("))
        #expect(viewSource.contains("UsageExploreAttributionGridView("))
        #expect(viewSource.contains("UsageSessionsTabContentView("))
        #expect(viewSource.contains("UsageRequestsTabContentView("))
        #expect(overviewHeroSource.contains("UsageCostSpectrumInlineView("), "UsageOverviewHeroSection must inline 4-bucket cost spectrum")
        #expect(overviewHeroSource.contains("UsageCostAnatomyLegendLayoutMachine"), "UsageOverviewHeroSection 4-habit rail must use hysteresis layout FSM")
        #expect(exploreGridSource.contains("UsageExploreGridLayoutMachine"), "UsageExploreAttributionGridView must drive 820pt±7pt UsageExploreGridLayoutMachine")
        #expect(!scatterSource.contains("UsageCostAnatomyBlockView"), "UsageScatterPlotView must eliminate duplicate bottom cost anatomy block")
        #expect(scatterSource.contains("UsageScatterOutlierReason"), "UsageScatterPlotView must color outliers strictly from UsageScatterOutlierReason")
        #expect(heatmapSource.contains("drillIntoHeatmapCell("), "UsageActivityHeatmapView must wire C3 cell drill-down")

        let attributionPanelBlock = try #require(structBlock(named: "internal struct UsageAttributionPanelContentView", in: workspacesSource))
        #expect(attributionPanelBlock.contains("LazyVStack(alignment: .leading, spacing: 0)"), "UsageAttributionPanelContentView must virtualize rows with LazyVStack")
        #expect(attributionPanelBlock.contains("ForEach(rows) { @Sendable"), "UsageAttributionPanelContentView must use @Sendable ForEach")

        let sessionsTabBlock = try #require(structBlock(named: "internal struct UsageSessionsTabContentView", in: sessionsSource))
        #expect(sessionsTabBlock.contains("LazyVStack(alignment: .leading, spacing: 0)"), "UsageSessionsTabContentView must virtualize session tree with LazyVStack")
        #expect(sessionsTabBlock.contains("ForEach(rows) { @Sendable"), "UsageSessionsTabContentView must use @Sendable ForEach")

        // Per-request virtualization, zero-horizontal-scroll dual-mode layout, B8 toolbar, zero-loss detail pages, and refresh interval contracts
        #expect(reqTableSource.contains("NSTableView"), "UsageRequestTableView must virtualize per-request rows with AppKit NSTableView")
        #expect(reqTableSource.contains("usesAutomaticRowHeights = false"), "UsageRequestTableView must enforce fixed row height")
        #expect(reqTableSource.contains("hasHorizontalScroller = false"), "UsageRequestTableView must disable horizontal scrolling")
        #expect(reqTableSource.contains("enum UsageRequestTableLayoutMode"), "UsageRequestTableView must use explicit UsageRequestTableLayoutMode enum")
        #expect(reqTableSource.contains("HimalayaOverlayScroller.enforce("), "UsageRequestTableView must enforce overlay scrollers")
        #expect(!reqTableSource.contains("NSHostingView"), "UsageRequestTableView cells must stay pure AppKit without NSHostingView")
        #expect(reqTableSource.contains("internal struct UsageRequestToolbarView"), "UsageRequestTableView must expose B8 diagnostic filter & debounced search toolbar")
        #expect(reqTableSource.contains("viewModel.isSearchPending"), "UsageRequestToolbarView must gate search indicator via isSearchPending")
        #expect(sessionDetailSource.contains("usageSessionDetailStepSpeedFirstTokenValue("), "UsageSessionDetailPageView Card 5 must expose B9 speed & TTFT")
        #expect(sessionDetailSource.contains("triggerCopyConfirmation("), "UsageSessionDetailPageView must route copy confirmation through 900ms Hitstop FSM")
        #expect(reqSheetSource.contains("UsageRequestDetailPageView"), "UsageRequestDetailSheet.swift must host in-page UsageRequestDetailPageView")
        #expect(reqSheetSource.contains("UsageDetailBreadcrumbBar"), "UsageRequestDetailSheet.swift must render UsageDetailBreadcrumbBar")
        #expect(reqSheetSource.contains("cacheWrite1hUSD"), "UsageRequestDetailSheet must preserve conditional 1h cache write cost row for conservation")
        #expect(reqSheetSource.contains("triggerCopyConfirmation("), "UsageRequestDetailSheet must route copy confirmation through 900ms Hitstop FSM")
        #expect(!viewSource.contains("UsageRefreshIntervalMenuView"), "UsageModuleView must not inline persistent refresh interval controls; configure in Settings")
        #expect(viewSource.contains("widthPolicy: .workbench"), "UsageModuleView must use .workbench full-width policy")
        #expect(!viewSource.contains("systemImage: \"gearshape\""), "UsageModuleView must not duplicate the sidebar Settings shortcut in its page header")

        // Settings hosts persistent Data & Logs preferences; Logs keeps a card-free pinned filter bar without duplicate Settings gear
        let logsFile = repoRoot.appendingPathComponent("Sources/HimalayaApp/Features/Logs/LogsModuleView.swift")
        let logsSource = try String(contentsOf: logsFile, encoding: .utf8)
        #expect(logsSource.contains("widthPolicy: .workbench"), "LogsModuleView must use .workbench full-width policy")
        #expect(!logsSource.contains("globalLogLevel"), "LogsModuleView must not inline global output level settings; configure in Settings")
        #expect(logsSource.contains("LogsFilterBarView("), "LogsModuleView must render a card-free single-row filter bar")
        #expect(!logsSource.contains("systemImage: \"gearshape\""), "LogsModuleView must not duplicate the sidebar Settings shortcut in its page header")
        #expect(logsSource.contains("systemImage: \"ellipsis\""), "LogsModuleView must group secondary file actions inside an ellipsis menu")
        let logsFilterBlock = try #require(structBlock(named: "private struct LogsFilterBarView", in: logsSource))
        #expect(!logsFilterBlock.contains(".frame(width:"), "LogsFilterBarView must use minWidth/maxWidth instead of fixed width for localized pills")

        let settingsFile = repoRoot.appendingPathComponent("Sources/HimalayaApp/Features/Settings/SettingsModuleView.swift")
        let settingsSource = try String(contentsOf: settingsFile, encoding: .utf8)
        let dataAndLogsCardBlock = try #require(structBlock(named: "private struct SettingsDataAndLogsCardView", in: settingsSource))
        #expect(dataAndLogsCardBlock.contains("preferencesController.usageRefreshInterval"), "Settings Card 03 must own Usage auto-refresh interval")
        #expect(dataAndLogsCardBlock.contains("preferencesController.proxyMonitorInterval"), "Settings Card 03 must own Proxy auto-probe cadence")
        #expect(dataAndLogsCardBlock.contains("HimalayaMenuButton("), "Settings Card 03 must use bounded HimalayaMenuButton for Usage auto-refresh to prevent 640pt narrow-window collision")
        #expect(dataAndLogsCardBlock.contains("$preferencesController.logLevel"), "Settings Card 03 must own global log output level")

        let toolbarInteractiveTargets = [
            "private struct UsageRequestDiagnosticFilterOptionButton",
            "private struct UsageRequestSearchClearButton"
        ]
        for marker in toolbarInteractiveTargets {
            let block = try #require(structBlock(named: marker, in: reqTableSource))
            #expect(block.contains("minHeight: HimalayaHitTarget.minimum"), "\(marker): must enforce 44pt invisible hit target")
            #expect(block.contains(".focusEffectDisabled()"), "\(marker): must disable default focus ring")
            #expect(block.contains("HimalayaFocusRing("), "\(marker): must pair with HimalayaFocusRing")
            #expect(block.contains(".help("), "\(marker): must expose tooltip")
            #expect(block.contains(".accessibilityLabel("), "\(marker): must expose accessibilityLabel")
        }
    }

    @Test("All 5 workspace modules adopt HimalayaPageScaffold and zero ViewThatFits exists across HimalayaDesign and HimalayaApp")
    func verifyUnifiedPageScaffoldAndZeroViewThatFits() throws {
        let moduleViews: [(path: String, moduleID: String)] = [
            ("Sources/HimalayaApp/Features/Proxy/ProxyHubModuleView.swift", ".proxy"),
            ("Sources/HimalayaApp/Features/Antigravity/AntigravityModuleView.swift", ".antigravity"),
            ("Sources/HimalayaApp/Features/Usage/UsageModuleView.swift", ".usage"),
            ("Sources/HimalayaApp/Features/Logs/LogsModuleView.swift", ".logs"),
            ("Sources/HimalayaApp/Features/Compute/ComputeModuleView.swift", ".compute"),
            ("Sources/HimalayaApp/Features/Settings/SettingsModuleView.swift", ".settings")
        ]

        for entry in moduleViews {
            let fileURL = repoRoot.appendingPathComponent(entry.path)
            let source = try String(contentsOf: fileURL, encoding: .utf8)
            #expect(
                source.contains("HimalayaPageScaffold("),
                "\(entry.path) must adopt unified HimalayaPageScaffold"
            )
            #expect(
                source.contains("WorkspaceModuleIconView(moduleID: \(entry.moduleID)"),
                "\(entry.path) must inject unified WorkspaceModuleIconView(moduleID: \(entry.moduleID), ...)"
            )
        }

        let scaffoldFile = repoRoot.appendingPathComponent("Sources/HimalayaDesign/Components/HimalayaPageScaffold.swift")
        let scaffoldSource = try String(contentsOf: scaffoldFile, encoding: .utf8)
        #expect(scaffoldSource.contains("public enum HimalayaPageWidthPolicy"), "HimalayaPageScaffold must define explicit HimalayaPageWidthPolicy (.reading / .workbench)")
        #expect(!scaffoldSource.contains("alignment: .center"), "HimalayaPageScaffold must anchor all pages to leading edge rather than centered floating canvas")

        let roots = [
            repoRoot.appendingPathComponent("Sources/HimalayaDesign"),
            repoRoot.appendingPathComponent("Sources/HimalayaApp")
        ]
        let viewThatFitsRegex = try NSRegularExpression(pattern: #"\bViewThatFits\b"#)
        var violations: [String] = []

        for root in roots {
            let files = try swiftFilesRecursively(in: root)
            #expect(!files.isEmpty)
            for file in files {
                let source = try String(contentsOf: file, encoding: .utf8)
                let relativePath = file.path.replacingOccurrences(of: repoRoot.path + "/", with: "")
                for (lineNumber, line) in nonCommentLines(in: source) {
                    let range = NSRange(line.startIndex..<line.endIndex, in: line)
                    if viewThatFitsRegex.firstMatch(in: line, range: range) != nil {
                        violations.append("\(relativePath):\(lineNumber): \(line.trimmingCharacters(in: .whitespaces))")
                    }
                }
            }
        }

        #expect(
            violations.isEmpty,
            "ViewThatFits is forbidden across HimalayaDesign and HimalayaApp (use deterministic .onGeometryChange): \(violations.joined(separator: "; "))"
        )
    }

    @Test("HimalayaDesign forbids borderlessButton menus, non-integer subpixel offsets, and ungated animations")
    func verifyMenuStyleZeroSubpixelOffsetAndReduceMotion() throws {
        let designRoot = repoRoot.appendingPathComponent("Sources/HimalayaDesign")
        let allDesignFiles = try swiftFilesRecursively(in: designRoot)
        #expect(!allDesignFiles.isEmpty)

        let subpixelOffsetRegex = try NSRegularExpression(pattern: #"\.offset\([^)]*(?:x|y):\s*-?\d+\.\d+"#)
        var borderlessViolations: [String] = []
        var subpixelViolations: [String] = []

        for file in allDesignFiles {
            let source = try String(contentsOf: file, encoding: .utf8)
            let relativePath = file.path.replacingOccurrences(of: repoRoot.path + "/", with: "")
            for (lineNumber, line) in nonCommentLines(in: source) {
                if line.contains(".menuStyle(.borderlessButton)") {
                    borderlessViolations.append("\(relativePath):\(lineNumber)")
                }
                let range = NSRange(line.startIndex..<line.endIndex, in: line)
                if subpixelOffsetRegex.firstMatch(in: line, range: range) != nil {
                    subpixelViolations.append("\(relativePath):\(lineNumber): \(line.trimmingCharacters(in: .whitespaces))")
                }
            }
        }

        #expect(
            borderlessViolations.isEmpty,
            "HimalayaDesign must never use .menuStyle(.borderlessButton): \(borderlessViolations.joined(separator: ", "))"
        )
        #expect(
            subpixelViolations.isEmpty,
            "HimalayaDesign must never use non-integer subpixel .offset(x:/y:): \(subpixelViolations.joined(separator: "; "))"
        )

        // Every component file using animated curves, scaleEffect, or repeatForever must honor accessibilityReduceMotion
        let componentsDir = designRoot.appendingPathComponent("Components")
        let componentFiles = try swiftFiles(in: componentsDir)
        let motionTokens = [".snappy(", ".smooth(", ".spring(", ".scaleEffect(", "repeatForever"]
        var reduceMotionViolations: [String] = []

        for file in componentFiles {
            let source = try String(contentsOf: file, encoding: .utf8)
            let codeOnly = nonCommentLines(in: source).map(\.text).joined(separator: "\n")
            let usesMotion = motionTokens.contains { codeOnly.contains($0) }
            if usesMotion && !codeOnly.contains("accessibilityReduceMotion") {
                reduceMotionViolations.append(file.lastPathComponent)
            }
        }

        #expect(
            reduceMotionViolations.isEmpty,
            "Animated component files must read accessibilityReduceMotion: \(reduceMotionViolations.joined(separator: ", "))"
        )

        // Motion tokens in Tokens.swift must require explicit reduceMotion: Bool parameters
        let tokensSource = try String(
            contentsOf: designRoot.appendingPathComponent("Tokens/Tokens.swift"),
            encoding: .utf8
        )
        #expect(tokensSource.contains("public static func press(reduceMotion: Bool) -> Animation?"))
        #expect(tokensSource.contains("public static func fast(reduceMotion: Bool) -> Animation?"))
        #expect(tokensSource.contains("public static func standard(reduceMotion: Bool) -> Animation?"))
    }

    @Test("Icon-only button components expose accessibilityLabel and Logs surfaces contain zero terminal metaphors")
    func verifyIconAccessibilityAndNoTerminalLogs() throws {
        let iconButtons: [(path: String, marker: String)] = [
            ("Sources/HimalayaDesign/Components/HimalayaButtons.swift", "public struct HimalayaIconButton"),
            ("Sources/HimalayaDesign/Components/HimalayaButtons.swift", "public struct HimalayaIconMenuButton"),
            ("Sources/HimalayaApp/Shell/SidebarNavItem.swift", "struct SidebarToggleButton"),
            ("Sources/HimalayaDesign/Components/FeatureExplainerPopover.swift", "public struct HimalayaHelpPopoverTrigger")
        ]

        for item in iconButtons {
            let fileURL = repoRoot.appendingPathComponent(item.path)
            let source = try String(contentsOf: fileURL, encoding: .utf8)
            let block = try #require(
                structBlock(named: item.marker, in: source),
                "Missing expected icon button struct `\(item.marker)` in \(item.path)"
            )
            #expect(
                block.contains(".accessibilityLabel("),
                "\(item.marker) in \(item.path) must explicitly set .accessibilityLabel(...)"
            )
        }

        let sourcesRoot = repoRoot.appendingPathComponent("Sources")
        let allSourceFiles = try swiftFilesRecursively(in: sourcesRoot)
        let logFiles = allSourceFiles.filter { url in
            let name = url.lastPathComponent
            return name.hasPrefix("Logs") || name.hasPrefix("LogStream")
        }
        #expect(
            logFiles.contains { $0.lastPathComponent == "LogsModuleMark.swift" },
            "Expected LogsModuleMark.swift in Logs* scan"
        )
        #expect(
            logFiles.contains { $0.lastPathComponent == "LogsModuleView.swift" },
            "Expected LogsModuleView.swift in Logs* scan"
        )

        var terminalViolations: [String] = []
        for file in logFiles {
            let source = try String(contentsOf: file, encoding: .utf8)
            let relativePath = file.path.replacingOccurrences(of: repoRoot.path + "/", with: "")
            for (lineNumber, line) in nonCommentLines(in: source) {
                if line.contains("apple.terminal") || line.contains(">_") {
                    terminalViolations.append("\(relativePath):\(lineNumber): \(line.trimmingCharacters(in: .whitespaces))")
                }
            }
        }

        #expect(
            terminalViolations.isEmpty,
            "Logs* files and LogsModuleMark.swift must never use terminal metaphors (`apple.terminal` or `>_`): \(terminalViolations.joined(separator: "; "))"
        )
    }

    @Test("Non-singleton HimalayaToastCenter deallocates cleanly with zero retain cycle after presenting floating panel")
    @MainActor
    func verifyToastCenterZeroRetainCycle() {
        // Ensure AppKit NSApp is initialized so ToastPanelController + NSHostingView<ToastStackHostView>
        // are genuinely instantiated rather than bypassed by `guard NSApp != nil`.
        _ = NSApplication.shared
        #expect(NSApp != nil, "NSApp must be initialized to exercise ToastPanelController lifecycle")

        weak var weakCenter: HimalayaToastCenter?
        autoreleasepool {
            var localCenter: HimalayaToastCenter? = HimalayaToastCenter(presentsPanel: true)
            weakCenter = localCenter
            #expect(weakCenter != nil)

            _ = localCenter?.show("Retain-cycle verification toast", tone: .info)
            localCenter?.updateTheme(HimalayaTheme(palette: .glacier, colorScheme: .dark))
            localCenter?.dismissAll()
            localCenter = nil
        }

        #expect(
            weakCenter == nil,
            "HimalayaToastCenter leaked via ToastPanelController -> NSHostingView -> ToastStackHostView strong reference cycle"
        )
    }

    @Test("Sources/HimalayaApp and Sources/HimalayaDesign custom controls using .focusEffectDisabled() pair every occurrence with HimalayaFocusRing")
    func verifyAppCustomButtonsPairFocusRingWithFocusEffectDisabled() throws {
        let roots = [
            repoRoot.appendingPathComponent("Sources/HimalayaApp"),
            repoRoot.appendingPathComponent("Sources/HimalayaDesign")
        ]

        var violations: [String] = []
        var scannedAppFiles = 0
        var scannedDesignFiles = 0

        for (rootIndex, root) in roots.enumerated() {
            let files = try swiftFilesRecursively(in: root)
            for file in files {
                let source = try String(contentsOf: file, encoding: .utf8)
                let codeOnly = nonCommentLines(in: source).map(\.text).joined(separator: "\n")
                let disabledCount = codeOnly.components(separatedBy: ".focusEffectDisabled()").count - 1
                guard disabledCount > 0 else { continue }

                if rootIndex == 0 {
                    scannedAppFiles += 1
                } else {
                    scannedDesignFiles += 1
                }
                let focusRingCount = codeOnly.components(separatedBy: "HimalayaFocusRing(").count - 1
                if focusRingCount < disabledCount {
                    let relativePath = file.path.replacingOccurrences(of: repoRoot.path + "/", with: "")
                    violations.append(
                        "\(relativePath): found \(disabledCount) `.focusEffectDisabled()` vs \(focusRingCount) `HimalayaFocusRing(`"
                    )
                }
            }
        }

        #expect(scannedAppFiles >= 8, "Expected >= 8 custom-control files under Sources/HimalayaApp")
        #expect(scannedDesignFiles >= 6, "Expected >= 6 custom-control files under Sources/HimalayaDesign (including HimalayaToast.swift)")
        #expect(
            violations.isEmpty,
            "Every custom button in Sources/HimalayaApp/** and Sources/HimalayaDesign/** that disables default focus ring MUST pair with HimalayaFocusRing: \(violations.joined(separator: "; "))"
        )
    }

    @Test("Zero two-line setting rows: compile-time subtitle ban, single-line Proxy/Antigravity/Settings cards, and 2pt update rail")
    func verifyZeroTwoLineSettingRows() throws {
        // 1. Design tokens & HimalayaLatencyCapsule formatter invariants
        #expect(HimalayaFieldWidth.host == 204)
        #expect(HimalayaFieldWidth.port == 112)
        #expect(HimalayaLatencyCapsule.defaultMinWidth == 82)
        #expect(HimalayaLatencyCapsule.formatLatencyMs(0) == "<1 ms")
        #expect(HimalayaLatencyCapsule.formatLatencyMs(14) == "14 ms")
        #expect(HimalayaLatencyCapsule.formatLatencyMs(999) == "999 ms")
        #expect(HimalayaLatencyCapsule.formatLatencyMs(1200) == "1.2 s")

        // 2. HimalayaFormRows.swift compile-time lock: zero `subtitle` parameter on LabeledRow / HimalayaToggleRow
        let formRowsFile = repoRoot.appendingPathComponent("Sources/HimalayaDesign/Components/HimalayaFormRows.swift")
        let formRowsSource = try String(contentsOf: formRowsFile, encoding: .utf8)
        let labeledRowBlock = try #require(structBlock(named: "public struct LabeledRow", in: formRowsSource))
        let toggleRowBlock = try #require(structBlock(named: "public struct HimalayaToggleRow", in: formRowsSource))

        #expect(!labeledRowBlock.contains("subtitle"), "LabeledRow must not accept a subtitle parameter")
        #expect(labeledRowBlock.contains("helpText: String? = nil"), "LabeledRow must expose helpText tooltip parameter")
        #expect(!toggleRowBlock.contains("subtitle"), "HimalayaToggleRow must not accept a subtitle parameter")
        #expect(toggleRowBlock.contains("helpText: String? = nil"), "HimalayaToggleRow must expose helpText tooltip parameter")
        #expect(formRowsSource.contains("isWarning: Bool = false"), "himalayaInputChrome must support zero-shift amber warning stroke")

        // 3. ProxyHubExternalCard.swift: zero subtitle rows, zero ExternalFieldRow, zero probeMode
        let proxyExternalFile = repoRoot.appendingPathComponent("Sources/HimalayaApp/Features/Proxy/ProxyHubExternalCard.swift")
        let proxyExternalSource = try String(contentsOf: proxyExternalFile, encoding: .utf8)
        #expect(!proxyExternalSource.contains("subtitle:"), "ProxyHubExternalCard must not pass subtitle: to setting rows")
        #expect(!proxyExternalSource.contains("ExternalFieldRow"), "ProxyHubExternalCard must reuse strict single-line LabeledRow")
        #expect(!proxyExternalSource.contains("probeMode"), "ProxyHubExternalCard must contain zero probeMode references")

        // 4. Antigravity v4 single-focal cockpit & editable LaunchArgumentsSheet: zero subtitle rows, single focal orb, and SheetChrome
        let agModuleFile = repoRoot.appendingPathComponent("Sources/HimalayaApp/Features/Antigravity/AntigravityModuleView.swift")
        let agModuleSource = try String(contentsOf: agModuleFile, encoding: .utf8)
        let cockpitStageBlock = try #require(structBlock(named: "private struct AntigravityCockpitStageView", in: agModuleSource))
        #expect(cockpitStageBlock.contains("AntigravityTargetPillSwitcher("), "v4 cockpit must render top App | CLI floating pill switcher")
        #expect(cockpitStageBlock.contains("AntigravityKineticOrbStage("), "v4 cockpit must render single centered kinetic orb")
        #expect(cockpitStageBlock.contains("AntigravityDiagnosticsCapsuleButton("), "v4 cockpit must render bottom progressive-disclosure diagnostics capsule")
        #expect(!agModuleSource.contains("subtitle:"), "AntigravityModuleView must not pass subtitle: to setting rows")

        let launchSheetFile = repoRoot.appendingPathComponent("Sources/HimalayaApp/Features/Antigravity/LaunchArgumentsSheet.swift")
        let launchSheetSource = try String(contentsOf: launchSheetFile, encoding: .utf8)
        #expect(launchSheetSource.contains("HimalayaSheetChrome("), "LaunchArgumentsSheet must adopt HimalayaSheetChrome")
        #expect(launchSheetSource.contains("LabeledRow("), "LaunchArgumentsSheet must reuse strict single-line LabeledRow")
        #expect(launchSheetSource.contains("HimalayaToggleRow("), "LaunchArgumentsSheet must reuse strict single-line HimalayaToggleRow")
        #expect(!launchSheetSource.contains("subtitle:"), "LaunchArgumentsSheet must not pass subtitle: to setting rows")

        // 5. AntigravityNetworkCheckCard.swift Card 01: 5 checklist rows strictly single-line 48pt key-value
        let agCheckFile = repoRoot.appendingPathComponent("Sources/HimalayaApp/Features/Antigravity/AntigravityNetworkCheckCard.swift")
        let agCheckSource = try String(contentsOf: agCheckFile, encoding: .utf8)
        let diagRowBlock = try #require(structBlock(named: "private struct DiagnosticChecklistRowView", in: agCheckSource))
        #expect(!diagRowBlock.contains("VStack("), "DiagnosticChecklistRowView must be strict single-line key-value (no VStack)")
        #expect(diagRowBlock.contains(".frame(height: HimalayaControlHeight.rowMin)"))
        #expect(diagRowBlock.contains(".truncationMode(.middle)"))
        #expect(diagRowBlock.contains(".help("))

        // 6. SettingsModuleView.swift Card 04: constant 48pt single-line update row + 2pt bottom inner-rail progress bar
        let settingsFile = repoRoot.appendingPathComponent("Sources/HimalayaApp/Features/Settings/SettingsModuleView.swift")
        let settingsSource = try String(contentsOf: settingsFile, encoding: .utf8)
        let updateRowBlock = try #require(structBlock(named: "private struct SettingsUpdateStatusRowView", in: settingsSource))
        let progressBarBlock = try #require(structBlock(named: "private struct SettingsUpdateProgressBarView", in: settingsSource))
        #expect(!updateRowBlock.contains("VStack("), "SettingsUpdateStatusRowView must be constant single-line (no two-line VStack)")
        #expect(updateRowBlock.contains(".frame(height: HimalayaControlHeight.rowMin)"))
        #expect(updateRowBlock.contains(".overlay(alignment: .bottom)"))
        #expect(updateRowBlock.contains("l10n.settingsVersionLabel"))
        #expect(updateRowBlock.contains(".frame(minWidth: 112, alignment: .trailing)"), "SettingsUpdateStatusRowView must anchor trailing action slot to minWidth: 112")
        #expect(updateRowBlock.contains("activeCheckPresentation == .retrying"), "SettingsUpdateStatusRowView must keep Retry button in-place while retrying")
        #expect(progressBarBlock.contains(".frame(height: 2)"), "SettingsUpdateProgressBarView must render a 2pt bottom inner rail")
        #expect(!settingsSource.contains("SettingsUpdateErrorSlotView"), "Settings Card 04 errors must stay inline via red status text + .help + Retry")

        // 7. AppUpdateViewModel always probes configured external proxy live via AppUpdateRouteCoordinator before checking/downloading updates
        let updateVMFile = repoRoot.appendingPathComponent("Sources/HimalayaApp/Features/Settings/AppUpdateViewModel.swift")
        let updateVMSource = try String(contentsOf: updateVMFile, encoding: .utf8)
        #expect(updateVMSource.contains("AppUpdateRouteCoordinator.resolve("), "AppUpdateViewModel must delegate live proxy preflight resolution to AppUpdateRouteCoordinator")
        #expect(updateVMSource.contains("probeForGate(config: config"), "AppUpdateViewModel must perform a fresh live proxy probe before update checks/downloads")
        let runCheckStart = try #require(updateVMSource.range(of: "private func runCheck(")?.lowerBound)
        let runStageStart = try #require(updateVMSource.range(of: "private func runStageDownload(")?.lowerBound)
        let runCheckSlice = updateVMSource[runCheckStart..<runStageStart]
        let checkPreflight = try #require(runCheckSlice.range(of: "resolveEffectiveRoutePreflightAsync()")?.lowerBound)
        let checkCall = try #require(runCheckSlice.range(of: "service.checkForUpdate(")?.lowerBound)
        #expect(checkPreflight < checkCall, "runCheck must execute live proxy preflight before calling service.checkForUpdate")
        let runStageSlice = updateVMSource[runStageStart...]
        let stagePreflight = try #require(runStageSlice.range(of: "resolveEffectiveRoutePreflightAsync()")?.lowerBound)
        let stageCall = try #require(runStageSlice.range(of: "service.stageUpdate(")?.lowerBound)
        #expect(stagePreflight < stageCall, "runStageDownload must execute live proxy preflight before calling service.stageUpdate")
    }

    @Test("Plan C unified layout tokens, hysteresis density transitions, number-free section headers, and sheet width")
    @MainActor
    func verifyPlanCLayoutTokensAndHysteresis() throws {
        // Unified layout metrics
        #expect(HimalayaPageMetrics.readingMaxWidth == 960)
        #expect(HimalayaPageMetrics.maxContentWidth == 960)
        #expect(HimalayaPageMetrics.horizontalPadding == 28)
        #expect(HimalayaPageMetrics.sectionSpacing == 16)
        #expect(HimalayaPageMetrics.toolbarSpacing == 10)
        #expect(HimalayaPageMetrics.headerDensityHysteresis == 14)
        #expect(HimalayaPageWidthPolicy.reading.maxWidth == 960)
        #expect(HimalayaPageWidthPolicy.workbench.maxWidth == .infinity)
        #expect(HimalayaSheetSize.standard.width == 520)
        #expect(HimalayaSheetSize.editor.width == 600)

        // Stateless initial classification
        #expect(HimalayaHeaderDensity.classify(contentWidth: 560) == .inline)
        #expect(HimalayaHeaderDensity.classify(contentWidth: 559) == .compact)
        #expect(HimalayaHeaderDensity.classify(contentWidth: 440) == .compact)
        #expect(HimalayaHeaderDensity.classify(contentWidth: 439) == .stacked)

        // Hysteresis deadband [553, 567) around inlineBreakpoint (560) prevents 1px oscillation
        #expect(HimalayaHeaderDensity.classify(contentWidth: 554, current: .inline) == .inline)
        #expect(HimalayaHeaderDensity.classify(contentWidth: 552, current: .inline) == .compact)
        #expect(HimalayaHeaderDensity.classify(contentWidth: 566, current: .compact) == .compact)
        #expect(HimalayaHeaderDensity.classify(contentWidth: 567, current: .compact) == .inline)

        // Hysteresis deadband [433, 447) around compactBreakpoint (440) prevents 1px oscillation
        #expect(HimalayaHeaderDensity.classify(contentWidth: 434, current: .compact) == .compact)
        #expect(HimalayaHeaderDensity.classify(contentWidth: 432, current: .compact) == .stacked)
        #expect(HimalayaHeaderDensity.classify(contentWidth: 446, current: .stacked) == .stacked)
        #expect(HimalayaHeaderDensity.classify(contentWidth: 447, current: .stacked) == .compact)

        // Direct multi-tier jumps
        #expect(HimalayaHeaderDensity.classify(contentWidth: 380, current: .inline) == .stacked)
        #expect(HimalayaHeaderDensity.classify(contentWidth: 700, current: .stacked) == .inline)

        // Permission guide 640pt narrow-window action row classification + hysteresis
        #expect(HimalayaPermissionGuideView.ActionRowLayout.classify(width: 460) == .inline)
        #expect(HimalayaPermissionGuideView.ActionRowLayout.classify(width: 459) == .stacked)
        #expect(HimalayaPermissionGuideView.ActionRowLayout.classify(width: 454, current: .inline) == .inline)
        #expect(HimalayaPermissionGuideView.ActionRowLayout.classify(width: 452, current: .inline) == .stacked)
        #expect(HimalayaPermissionGuideView.ActionRowLayout.classify(width: 466, current: .stacked) == .stacked)
        #expect(HimalayaPermissionGuideView.ActionRowLayout.classify(width: 467, current: .stacked) == .inline)

        // Structural contracts on ConcentricCard & HimalayaPageScaffold
        let concentricSource = try String(
            contentsOf: repoRoot.appendingPathComponent("Sources/HimalayaDesign/Components/ConcentricCard.swift"),
            encoding: .utf8
        )
        #expect(!concentricSource.contains("ReservedErrorSlot"), "Dead code ReservedErrorSlot must remain deleted")
        let cleanHeader = HimalayaSectionHeader("Appearance")
        #expect(cleanHeader.title == "Appearance")
        #expect(!concentricSource.contains("index:"), "HimalayaSectionHeader must remove legacy index: compatibility parameter")

        let scaffoldSource = try String(
            contentsOf: repoRoot.appendingPathComponent("Sources/HimalayaDesign/Components/HimalayaPageScaffold.swift"),
            encoding: .utf8
        )
        #expect(scaffoldSource.contains("pinnedSubheader"), "HimalayaPageScaffold must expose optional pinnedSubheader slot")
        #expect(scaffoldSource.contains("scrollSeparatorThreshold"), "HimalayaPageScaffold must reveal hairline separator on scroll")
        #expect(!scaffoldSource.contains("alignment: .center"), "HimalayaPageScaffold must remain leading-anchored")
        #expect(!scaffoldSource.contains("reserveStackedActionRow"), "HimalayaPageScaffold must remove deprecated reserveStackedActionRow parameter")
    }

    @Test("Brace-balanced structBlock handles nested private enums without premature truncation")
    func verifyStructBlockBraceBalancing() throws {
        let stateViewsSource = try String(
            contentsOf: repoRoot.appendingPathComponent("Sources/HimalayaDesign/Components/HimalayaStateViews.swift"),
            encoding: .utf8
        )
        let errorCardBlock = try #require(structBlock(named: "public struct HimalayaErrorCardView", in: stateViewsSource))
        #expect(errorCardBlock.contains("private enum DetailsPhase"))
        #expect(errorCardBlock.contains("private func performCopy()"), "structBlock must not truncate at nested private enum")
        #expect(!errorCardBlock.contains("public struct HimalayaPermissionGuideView"), "structBlock must terminate at closing brace")
    }

    @Test("PopoverHoverPhase enforces 200ms open delay, 120ms close coyote-time grace, and pointer bridge cancellation")
    func verifyPopoverHoverPhaseStateMachine() {
        #expect(PopoverHoverPhase.hoverOpenDelayMs == 200)
        #expect(PopoverHoverPhase.hoverCloseGraceMs == 120)

        var phase: PopoverHoverPhase = .idle
        #expect(!phase.isHoveringTrigger)

        // Hover enter arms 200ms timer; leaving before 200ms cancels cleanly
        #expect(phase.transition(.triggerHoverChanged(true)) == [.scheduleOpenTimer])
        #expect(phase == .armingOpen)
        #expect(phase.isHoveringTrigger)
        #expect(phase.transition(.triggerHoverChanged(false)) == [.cancelTimer])
        #expect(phase == .idle)

        // Open timer fires -> activeOnTrigger + emits trigger hoverChanged(true)
        #expect(phase.transition(.triggerHoverChanged(true)) == [.scheduleOpenTimer])
        #expect(phase.transition(.openTimerFired) == [.emitTrigger(.hoverChanged(true))])
        #expect(phase == .activeOnTrigger)

        // Pointer exits trigger -> enters 120ms closingGrace (coyote time)
        #expect(phase.transition(.triggerHoverChanged(false)) == [.scheduleCloseTimer])
        #expect(phase == .closingGrace)

        // Pointer enters popover during grace window -> cancels close timer
        #expect(phase.transition(.popoverHoverChanged(true)) == [.cancelTimer])
        #expect(phase == .activeInsidePopover)

        // Pointer leaves popover -> re-enters closingGrace; returning to trigger cancels close
        #expect(phase.transition(.popoverHoverChanged(false)) == [.scheduleCloseTimer])
        #expect(phase == .closingGrace)
        #expect(phase.transition(.triggerHoverChanged(true)) == [.cancelTimer])
        #expect(phase == .activeOnTrigger)

        // Full exit -> close timer fires -> idle + emits hoverChanged(false)
        #expect(phase.transition(.triggerHoverChanged(false)) == [.scheduleCloseTimer])
        #expect(phase.transition(.closeTimerFired) == [.emitTrigger(.hoverChanged(false))])
        #expect(phase == .idle)

        // Reset from any state cancels timers and returns to idle
        _ = phase.transition(.triggerHoverChanged(true))
        #expect(phase.transition(.reset) == [.cancelTimer])
        #expect(phase == .idle)
    }

    @Test("LeadingIndicatorSlot visual precedence enforces 150ms anti-flicker gate before showing spinner")
    func verifyLeadingIndicatorSlotVisualResolution() {
        let sym: LeadingIndicatorIdleContent = .symbol(name: "arrow.clockwise", size: 12)
        let dot: LeadingIndicatorIdleContent = .dot(color: .green, diameter: 7)

        // First 150ms of loading: spinner must NOT appear; idle/confirmed stays undisturbed
        #expect(
            LeadingIndicatorSlot.resolveVisual(
                idleContent: sym,
                isLoading: true,
                isSpinnerDelayElapsed: false,
                isConfirmed: false
            ) == .idle
        )
        #expect(
            LeadingIndicatorSlot.resolveVisual(
                idleContent: .none,
                isLoading: true,
                isSpinnerDelayElapsed: false,
                isConfirmed: true
            ) == .confirmed
        )
        #expect(
            LeadingIndicatorSlot.resolveVisual(
                idleContent: .none,
                isLoading: true,
                isSpinnerDelayElapsed: false,
                isConfirmed: false
            ) == .empty
        )

        // After 150ms delay while still loading: spinner takes precedence
        #expect(
            LeadingIndicatorSlot.resolveVisual(
                idleContent: sym,
                isLoading: true,
                isSpinnerDelayElapsed: true,
                isConfirmed: true
            ) == .spinner
        )

        // Non-loading states: confirmed > idle > empty
        #expect(
            LeadingIndicatorSlot.resolveVisual(
                idleContent: sym,
                isLoading: false,
                isSpinnerDelayElapsed: true,
                isConfirmed: true
            ) == .confirmed
        )
        #expect(
            LeadingIndicatorSlot.resolveVisual(
                idleContent: dot,
                isLoading: false,
                isSpinnerDelayElapsed: false,
                isConfirmed: false
            ) == .idle
        )
        #expect(
            LeadingIndicatorSlot.resolveVisual(
                idleContent: .none,
                isLoading: false,
                isSpinnerDelayElapsed: false,
                isConfirmed: false
            ) == .empty
        )
    }

    @Test("HimalayaErrorCardView prevents silent 3-line truncation and deduplicates identical details")
    func verifyErrorCardContentResolution() {
        // Short single-line summary without details -> non-expandable
        let shortRes = HimalayaErrorCardView.resolveContent(summary: "Connection refused", details: nil)
        #expect(shortRes.mode == .none)
        #expect(!shortRes.canExpand)
        #expect(shortRes.copyPayload == "Connection refused")

        // Multi-line summary without details -> expands in-place
        let multiLine = "Proxy handshake failed\nDetail: EOF from 127.0.0.1:7897"
        let multiRes = HimalayaErrorCardView.resolveContent(summary: multiLine, details: nil)
        #expect(multiRes.mode == .expandSummaryInPlace)
        #expect(multiRes.canExpand)
        #expect(multiRes.copyPayload == multiLine)

        // Long summary (> 120 chars) without details -> expands in-place
        let longSummary = String(repeating: "a", count: HimalayaErrorCardView.inlineExpandCharacterThreshold + 1)
        let longRes = HimalayaErrorCardView.resolveContent(summary: longSummary, details: nil)
        #expect(longRes.mode == .expandSummaryInPlace)
        #expect(longRes.canExpand)
        #expect(longRes.copyPayload == longSummary)

        // Duplicate short details == summary -> non-expandable and no doubled copy payload
        let dupShort = HimalayaErrorCardView.resolveContent(summary: "Authorization denied", details: "Authorization denied")
        #expect(dupShort.mode == .none)
        #expect(!dupShort.canExpand)
        #expect(dupShort.copyPayload == "Authorization denied")

        // Duplicate long details == summary -> expands in-place without redundant details box or doubled copy
        let dupLong = HimalayaErrorCardView.resolveContent(summary: longSummary, details: longSummary)
        #expect(dupLong.mode == .expandSummaryInPlace)
        #expect(dupLong.canExpand)
        #expect(dupLong.copyPayload == longSummary)

        // Distinct summary & details -> separate monospaced detail box + combined copy payload
        let distinct = HimalayaErrorCardView.resolveContent(summary: "Scan failed", details: "SQLITE_BUSY: database locked")
        #expect(distinct.mode == .separateDetailsBox("SQLITE_BUSY: database locked"))
        #expect(distinct.canExpand)
        #expect(distinct.copyPayload == "Scan failed\n\nSQLITE_BUSY: database locked")
    }

    @Test("HimalayaToastCenter enforces CJK duration, eviction, localization, and panel-shrink hover recovery")
    @MainActor
    func verifyToastCenterBehaviorAndShrinkHoverRecovery() async throws {
        _ = NSApplication.shared

        // Duration formula: clamps [1.5, 6.0], CJK weighted 2x ASCII, action fixed at 5.0s
        #expect(HimalayaToastCenter.computeDuration(message: "OK", hasAction: false) == 1.5)
        #expect(HimalayaToastCenter.computeDuration(message: "Saved", hasAction: true) == 5.0)
        let asciiDur = HimalayaToastCenter.computeDuration(message: String(repeating: "a", count: 30), hasAction: false)
        let cjkDur = HimalayaToastCenter.computeDuration(message: String(repeating: "测", count: 30), hasAction: false)
        #expect(cjkDur > asciiDur)
        #expect(HimalayaToastCenter.computeDuration(message: String(repeating: "测", count: 200), hasAction: false) == 6.0)

        let center = HimalayaToastCenter(presentsPanel: true)
        defer { center.dismissAll() }

        // Localized dismiss tooltip propagation
        center.updateDismissHelpText("关闭")
        #expect(center.dismissHelpText == "关闭")

        // Deduplication + max 3 visible + loading exemption
        let loadingID = center.show("Loading…", tone: .loading)
        let t1 = center.show("First toast", tone: .info, deduplicationKey: "k1")
        let t1Dup = center.show("First toast updated", tone: .info, deduplicationKey: "k1")
        #expect(t1 == t1Dup)
        let t2 = center.show("Second toast", tone: .success)
        let t3 = center.show("Third toast", tone: .warning)
        #expect(center.visibleItems.count == HimalayaToastCenter.maxVisibleCount)
        #expect(center.visibleItems.contains { $0.id == loadingID }, "Loading toast must be exempt from eviction")
        #expect(!center.visibleItems.contains { $0.id == t1 }, "Oldest non-loading toast should be evicted first")
        #expect(center.visibleItems.contains { $0.id == t2 })
        #expect(center.visibleItems.contains { $0.id == t3 })

        // Panel-shrink hover unstuck regression:
        // Enter hover -> dismiss one toast (shrinking panel) -> reconcile with pointer outside shrunk panel ->
        // hoverState must exit to idle and remaining non-loading toast must auto-dismiss after hover-linger.
        center.dismiss(id: loadingID)
        center.setHovering(true)
        #expect(center.isHovering)

        center.reconcileHoverState(pointerInsideBounds: true)
        #expect(center.isHovering, "Pointer still inside panel must keep hover pause active")

        center.dismiss(id: t2)
        center.reconcilePanelHoverIfNeeded(screenMouseLocation: NSPoint(x: -10_000, y: -10_000))
        #expect(!center.isHovering, "Pointer outside shrunk toast panel must immediately clear stuck hover state")

        // Verify the 1.0s hover-linger countdown actually fires and clears the remaining non-loading toast
        // Use bounded convergence polling so 3-vCPU CI @MainActor contention doesn't flake a tight single sleep.
        let lingerDeadline = ContinuousClock.now + .seconds(15)
        while !center.visibleItems.isEmpty && ContinuousClock.now < lingerDeadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(center.visibleItems.isEmpty, "Remaining non-loading toast must auto-dismiss after 1.0s hover-linger")
    }

    // MARK: - Proxy Sentinel A3 Visual, Zero-Emoji, Zero-Canvas & Workbench Layout Contracts

    private func isForbiddenEmojiScalar(_ scalar: Unicode.Scalar) -> Bool {
        if scalar.properties.isEmojiPresentation {
            return true
        }
        let v = scalar.value
        if (0x1F1E6...0x1F1FF).contains(v) || v == 0xFE0F || v == 0x200D {
            return true
        }
        return false
    }

    @Test("Proxy A3 contract: zero Emoji across all Proxy sources and L10n Proxy section (anti-false-green)")
    func verifyProxyA3ZeroEmojiContract() throws {
        let proxyCoreDir = repoRoot.appendingPathComponent("Sources/HimalayaCore/Proxy", isDirectory: true)
        let proxyViewsDir = repoRoot.appendingPathComponent("Sources/HimalayaApp/Features/Proxy", isDirectory: true)
        let infraNetworkDir = repoRoot.appendingPathComponent("Sources/HimalayaInfra/Network", isDirectory: true)
        let runtimeDir = repoRoot.appendingPathComponent("Sources/HimalayaCore/Runtime", isDirectory: true)

        var targetFiles: [URL] = []
        targetFiles.append(contentsOf: try swiftFilesRecursively(in: proxyCoreDir))
        targetFiles.append(contentsOf: try swiftFilesRecursively(in: proxyViewsDir))

        let infraMatches = try swiftFilesRecursively(in: infraNetworkDir).filter { url in
            let name = url.lastPathComponent
            return name.contains("Proxy") || name.contains("Sentinel") || name.contains("Traceroute") || name.contains("GeoIP")
        }
        #expect(!infraMatches.isEmpty, "Anti-false-green: expected Proxy/Sentinel/Traceroute files in HimalayaInfra/Network")
        targetFiles.append(contentsOf: infraMatches)

        let runtimeMatches = try swiftFilesRecursively(in: runtimeDir).filter { url in
            let name = url.lastPathComponent
            return name.contains("ProxySentinel") || name.contains("RouteTrace") || name.contains("LeakAudit")
        }
        #expect(runtimeMatches.count >= 3, "Anti-false-green: expected 3 Proxy Sentinel state machines in HimalayaCore/Runtime")
        targetFiles.append(contentsOf: runtimeMatches)

        #expect(targetFiles.count >= 10, "Anti-false-green: expected >= 10 Proxy-related Swift files to scan, got \(targetFiles.count)")

        var violations: [String] = []
        for fileURL in targetFiles {
            let source = try String(contentsOf: fileURL, encoding: .utf8)
            for (index, line) in source.components(separatedBy: .newlines).enumerated() {
                for scalar in line.unicodeScalars where isForbiddenEmojiScalar(scalar) {
                    violations.append("\(fileURL.lastPathComponent):\(index + 1) U+\(String(scalar.value, radix: 16, uppercase: true))")
                }
            }
        }

        // Also scan L10n.swift Proxy Sentinel section (from MARK: - Proxy Sentinel Monitor & Leak Guard to EOF)
        let l10nURL = repoRoot.appendingPathComponent("Sources/HimalayaApp/Localization/L10n.swift")
        let l10nSource = try String(contentsOf: l10nURL, encoding: .utf8)
        let marker = "// MARK: - Proxy Sentinel Monitor & Leak Guard"
        let markerRange = try #require(l10nSource.range(of: marker), "Anti-false-green: L10n.swift must contain Proxy Sentinel section marker")
        let proxyL10nSlice = String(l10nSource[markerRange.lowerBound...])
        #expect(proxyL10nSlice.count > 1_000, "Anti-false-green: L10n Proxy section must be non-empty")

        for (index, line) in proxyL10nSlice.components(separatedBy: .newlines).enumerated() {
            for scalar in line.unicodeScalars where isForbiddenEmojiScalar(scalar) {
                violations.append("L10n.swift(proxy+\(index + 1)) U+\(String(scalar.value, radix: 16, uppercase: true))")
            }
        }

        #expect(violations.isEmpty, "Proxy A3 zero-Emoji contract violated: \(violations.prefix(10).joined(separator: ", "))")
    }

    @Test("Proxy A3 contract: zero repeatForever/pulse animations, zero Canvas, and zero .brightness( in Proxy views")
    func verifyProxyViewsZeroFlickerZeroCanvasContract() throws {
        let proxyViewsDir = repoRoot.appendingPathComponent("Sources/HimalayaApp/Features/Proxy", isDirectory: true)
        let files = try swiftFilesRecursively(in: proxyViewsDir)
        #expect(files.count >= 6, "Anti-false-green: expected >= 6 files in Features/Proxy, got \(files.count)")

        let canvasRegex = try Regex(#"\bCanvas\s*[\(\{]"#)
        let pulseRegex = try Regex(#"\b(pulseAnimation|isPulsing|pulseOpacity|pulseScale)\b"#)

        var violations: [String] = []
        for fileURL in files {
            let source = try String(contentsOf: fileURL, encoding: .utf8)
            for (lineNo, line) in nonCommentLines(in: source) {
                if line.contains(".repeatForever") {
                    violations.append("\(fileURL.lastPathComponent):\(lineNo) uses forbidden .repeatForever")
                }
                if line.contains(".brightness(") {
                    violations.append("\(fileURL.lastPathComponent):\(lineNo) uses forbidden .brightness(")
                }
                if line.firstMatch(of: canvasRegex) != nil {
                    violations.append("\(fileURL.lastPathComponent):\(lineNo) uses forbidden Canvas")
                }
                if line.firstMatch(of: pulseRegex) != nil {
                    violations.append("\(fileURL.lastPathComponent):\(lineNo) uses forbidden pulse animation state")
                }
            }
        }

        #expect(violations.isEmpty, "Proxy A3 animation/Canvas contract violated: \(violations.joined(separator: "; "))")
    }

    @Test("Proxy A3 contract: ProxyHubModuleView uses widthPolicy: .workbench and has no global primarySlot CTA")
    func verifyProxyHubWorkbenchAndNoGlobalPrimarySlotContract() throws {
        let hubURL = repoRoot.appendingPathComponent("Sources/HimalayaApp/Features/Proxy/ProxyHubModuleView.swift")
        let source = try String(contentsOf: hubURL, encoding: .utf8)
        #expect(!source.isEmpty, "Anti-false-green: ProxyHubModuleView.swift must be non-empty")

        let activeCode = nonCommentLines(in: source).map(\.text).joined(separator: "\n")
        #expect(
            activeCode.contains("widthPolicy: .workbench"),
            "ProxyHubModuleView must use widthPolicy: .workbench to align right rails across Header/Subheader/Body"
        )

        // Ensure no global primarySlot with non-empty CTA is passed to HimalayaPageScaffold
        if let primaryRange = activeCode.range(of: "primarySlot:") {
            let tail = String(activeCode[primaryRange.lowerBound...].prefix(120))
            #expect(
                tail.contains("EmptyView()"),
                "ProxyHubModuleView must not declare a global primarySlot CTA (found: \(tail))"
            )
        }

        // AntigravityModuleView, ComputeModuleView & SettingsModuleView must all use widthPolicy: .workbench
        for (relPath, desc) in [
            ("Sources/HimalayaApp/Features/Antigravity/AntigravityModuleView.swift", "AntigravityModuleView"),
            ("Sources/HimalayaApp/Features/Compute/ComputeModuleView.swift", "ComputeModuleView"),
            ("Sources/HimalayaApp/Features/Settings/SettingsModuleView.swift", "SettingsModuleView")
        ] {
            let url = repoRoot.appendingPathComponent(relPath)
            let viewSource = try String(contentsOf: url, encoding: .utf8)
            let viewCode = nonCommentLines(in: viewSource).map(\.text).joined(separator: "\n")
            #expect(
                viewCode.contains("widthPolicy: .workbench"),
                "\(desc) must use widthPolicy: .workbench so body cards align with the full-width header rail"
            )
        }
    }

    @Test("Leak Security Unified ConcentricCard contract: single card wrapping Hero+Ledger, zero floating footer, explicit layout enum, zero Canvas/brightness/subpixel offset, Equatable boundaries, LeadingIndicatorSlot, Coyote popover, HimalayaSheetChrome, a11y, reduceMotion, and single CTA")
    func verifyLeakSecurityOpenSanctuaryContract() throws {
        let proxyDir = repoRoot.appendingPathComponent("Sources/HimalayaApp/Features/Proxy", isDirectory: true)
        let leakURL = proxyDir.appendingPathComponent("ProxyLeakSentinelCardView.swift")
        let hubURL = proxyDir.appendingPathComponent("ProxyHubModuleView.swift")
        let explainerURL = repoRoot.appendingPathComponent("Sources/HimalayaDesign/Components/FeatureExplainerPopover.swift")
        let uiMachineURL = repoRoot.appendingPathComponent("Sources/HimalayaCore/Runtime/LeakSecurityUIMachine.swift")

        let leakSource = try String(contentsOf: leakURL, encoding: .utf8)
        let hubSource = try String(contentsOf: hubURL, encoding: .utf8)
        let explainerSource = try String(contentsOf: explainerURL, encoding: .utf8)
        let uiMachineSource = try String(contentsOf: uiMachineURL, encoding: .utf8)

        #expect(leakSource.count > 2_000, "Anti-false-green: ProxyLeakSentinelCardView.swift must be non-empty")
        #expect(uiMachineSource.count > 1_000, "Anti-false-green: LeakSecurityUIMachine.swift must be non-empty")

        let leakCode = nonCommentLines(in: leakSource).map(\.text).joined(separator: "\n")

        // 1. Unified ConcentricCard (Hero + Ledger together), zero floating bottom footer, zero 62/38 bento, zero duplicate inline test button
        #expect(!leakCode.contains("split6238"), "Leak Security must not retain legacy 62/38 split bento")
        #expect(!leakCode.contains("LeakWorkbenchLayoutTier"), "Leak Security must use core LeakSecurityLayoutTier instead of legacy split tier")
        #expect(!leakCode.contains("rightInspectorColumn"), "Leak Security must remove legacy 38% right inspector column")
        #expect(!leakCode.contains("InlineTestNowButton"), "Leak Security must not duplicate inline run-now CTA on ledger rows")
        #expect(!leakCode.contains("sentinelLeakRunNowInline"), "Leak Security must not render duplicate inline run-now CTA")
        #expect(!leakCode.contains("HimalayaBadge("), "Leak Security ledger must avoid pill-badge soup")
        #expect(!leakCode.contains("LeakWhisperFooterView"), "Leak Security must remove naked floating bottom LeakWhisperFooterView strip")
        #expect(!leakCode.contains("LeakWhisperFooterData"), "Leak Security must remove LeakWhisperFooterData")
        #expect(leakCode.contains("SanctuaryDiagnosticsLinkButton"), "Leak Security must surface quiet diagnostics link trigger inside Hero action bar")
        #expect(
            leakCode.components(separatedBy: "ConcentricCard {").count - 1 == 1,
            "Leak Security must wrap Hero + 4 Quiet Ledger rows together inside strictly ONE unified ConcentricCard"
        )
        #expect(!leakCode.contains("hasMeasuredWidth"), "Leak Security must use explicit LeakSecurityLayoutState enum instead of implicit hasMeasuredWidth bool")
        #expect(leakCode.contains("LeakSecurityLayoutState"), "Leak Security must use explicit LeakSecurityLayoutState enum")

        // 2. Single deduplicated primary CTA in ProxyHubModuleView (.leakAudit subheader returns EmptyView)
        let subheaderBlock = try #require(
            structBlock(named: "private struct ProxyWorkspaceSubheaderBar", in: hubSource),
            "Anti-false-green: ProxyWorkspaceSubheaderBar must exist in ProxyHubModuleView.swift"
        )
        let leakCaseRange = try #require(
            subheaderBlock.range(of: "case .leakAudit:"),
            "Anti-false-green: ProxyWorkspaceSubheaderBar must handle case .leakAudit:"
        )
        let leakCaseSlice = String(subheaderBlock[leakCaseRange.lowerBound...].prefix(220))
        #expect(
            leakCaseSlice.contains("EmptyView()") && !leakCaseSlice.contains("SentinelSweepActionButton("),
            "ProxyHubModuleView .leakAudit subheader must deduplicate CTA via EmptyView() (found: \(leakCaseSlice))"
        )

        // 3. Zero Canvas, zero .brightness(, zero non-integer subpixel .offset, zero ViewThatFits, zero Binding(
        #expect(!leakCode.contains("Canvas {") && !leakCode.contains("Canvas("), "ProxyLeakSentinelCardView must not use Canvas")
        #expect(!leakCode.contains(".brightness("), "ProxyLeakSentinelCardView must not use .brightness(")
        #expect(!leakCode.contains("ViewThatFits"), "ProxyLeakSentinelCardView must use deterministic .onGeometryChange, never ViewThatFits")
        #expect(!leakCode.contains("Binding("), "ProxyLeakSentinelCardView must not construct inline Binding(get:set:)")

        let subpixelOffsetRegex = try NSRegularExpression(pattern: #"\.offset\([^)]*(?:x|y):\s*-?\d+\.\d+"#)
        var subpixelViolations: [String] = []
        for (lineNo, line) in nonCommentLines(in: leakSource) {
            let range = NSRange(line.startIndex..<line.endIndex, in: line)
            if subpixelOffsetRegex.firstMatch(in: line, range: range) != nil {
                subpixelViolations.append("ProxyLeakSentinelCardView.swift:\(lineNo): \(line.trimmingCharacters(in: .whitespaces))")
            }
        }
        #expect(subpixelViolations.isEmpty, "ProxyLeakSentinelCardView must not use subpixel .offset: \(subpixelViolations.joined(separator: "; "))")

        // 4. Equatable view boundaries + narrow snapshot isolation
        let rootBlock = try #require(
            structBlock(named: "internal struct ProxyLeakSentinelCardView", in: leakSource),
            "Anti-false-green: ProxyLeakSentinelCardView struct must exist"
        )
        #expect(rootBlock.contains("ConcentricCard {"), "Root view must wrap Tier 1 Hero and Tier 2 Ledger inside ONE unified ConcentricCard")
        #expect(rootBlock.contains("HimalayaRowDivider()"), "Root view must separate Tier 1 Hero and Tier 2 Ledger with a clean hairline divider")
        #expect(rootBlock.contains("sentinel.leakSecuritySnapshot"), "Root view must project exclusively from sentinel.leakSecuritySnapshot")
        #expect(!rootBlock.contains("metricsByTargetID"), "Root view must not observe unrelated Connectivity metricsByTargetID")
        #expect(!rootBlock.contains("routeReport"), "Root view must not observe unrelated Route Path routeReport")
        #expect(rootBlock.contains(".equatable()"), "Root view must apply .equatable() boundaries to subviews")
        #expect(leakCode.contains("private struct LeakSanctuaryHeaderView: View, Equatable"))
        #expect(leakCode.contains("private struct LeakQuietLedgerSectionView: View, Equatable"))
        #expect(leakCode.contains("private struct LeakDiagnosticsSheetView: View, Equatable"))
        #expect(leakCode.contains("private struct LeakDiagnosticsEventRowView: View, Equatable"))
        #expect(uiMachineSource.contains("public enum LeakSecurityLayoutState"), "LeakSecurityUIMachine must define explicit LeakSecurityLayoutState enum")
        #expect(uiMachineSource.contains("LeakSecurityLayoutTier.classify("), "LeakSecurityLayoutState must delegate to LeakSecurityLayoutTier ±7pt hysteresis")
        #expect(hubSource.contains("sentinel.syncLeakSecuritySnapshot()"), "ProxyHubModuleView must refresh leakSecuritySnapshot on probeState/config updates")

        // 5. LeadingIndicatorSlot, Coyote-time Help Popover (PopoverHoverPhase), HimalayaSheetChrome, Reduce Motion
        #expect(leakCode.contains("LeadingIndicatorSlot("), "Leak Security must use LeadingIndicatorSlot for fixed-slot confirmation/spinner")
        #expect(leakCode.contains("HimalayaHelpPopoverTrigger("), "Leak Security must use HimalayaHelpPopoverTrigger")
        #expect(explainerSource.contains("PopoverHoverPhase"), "HimalayaHelpPopoverTrigger must be backed by PopoverHoverPhase coyote time")
        #expect(leakCode.contains("HimalayaSheetChrome("), "Diagnostics sheet must adopt HimalayaSheetChrome")
        #expect(leakCode.contains("accessibilityReduceMotion"), "Leak Security must honor accessibilityReduceMotion")
        #expect(leakCode.contains("HimalayaHaptics"), "Leak Security interactions must trigger HimalayaHaptics")

        // 6. Icon-only buttons & inline diagnostics link must expose BOTH .help and .accessibilityLabel
        let iconBtnBlock = try #require(
            structBlock(named: "private struct SanctuaryGhostIconButton", in: leakSource),
            "Anti-false-green: SanctuaryGhostIconButton must exist"
        )
        #expect(iconBtnBlock.contains(".help("), "SanctuaryGhostIconButton must set .help(...)")
        #expect(iconBtnBlock.contains(".accessibilityLabel("), "SanctuaryGhostIconButton must set .accessibilityLabel(...)")

        let diagLinkBlock = try #require(
            structBlock(named: "private struct SanctuaryDiagnosticsLinkButton", in: leakSource),
            "Anti-false-green: SanctuaryDiagnosticsLinkButton must exist"
        )
        #expect(diagLinkBlock.contains(".help("), "SanctuaryDiagnosticsLinkButton must set .help(...)")
        #expect(diagLinkBlock.contains(".accessibilityLabel("), "SanctuaryDiagnosticsLinkButton must set .accessibilityLabel(...)")
        #expect(diagLinkBlock.contains("HimalayaFocusRing("), "SanctuaryDiagnosticsLinkButton must pair focusEffectDisabled with HimalayaFocusRing")

        // 7. Zero emoji scalars in LeakSecurityUIMachine.swift as well
        var emojiViolations: [String] = []
        for (index, line) in uiMachineSource.components(separatedBy: .newlines).enumerated() {
            for scalar in line.unicodeScalars where isForbiddenEmojiScalar(scalar) {
                emojiViolations.append("LeakSecurityUIMachine.swift:\(index + 1) U+\(String(scalar.value, radix: 16, uppercase: true))")
            }
        }
        #expect(emojiViolations.isEmpty, "LeakSecurityUIMachine.swift must contain zero emoji: \(emojiViolations.joined(separator: ", "))")
    }

    @Test("Usage Atelier contract: zero Emoji across Usage sources & L10n, focus-ring pairing, and explicit hysteresis/draft/debounce/hitstop FSM invariants")
    func verifyUsageAtelierZeroEmojiAndExplicitUIMachinesContract() throws {
        // 1. Zero Emoji across all Usage Swift files (Core + Infra + App) and L10n Usage section (anti-false-green)
        let usageCoreFiles = try swiftFilesRecursively(in: repoRoot.appendingPathComponent("Sources/HimalayaCore/Usage", isDirectory: true))
        let usageInfraFiles = try swiftFilesRecursively(in: repoRoot.appendingPathComponent("Sources/HimalayaInfra/Usage", isDirectory: true))
        let usageAppFiles = try swiftFilesRecursively(in: repoRoot.appendingPathComponent("Sources/HimalayaApp/Features/Usage", isDirectory: true))
        #expect(
            usageAppFiles.contains { $0.lastPathComponent == "UsageAtelierPrimitives.swift" },
            "Anti-false-green: UsageApp scan must include UsageAtelierPrimitives.swift"
        )
        let allUsageFiles = usageCoreFiles + usageInfraFiles + usageAppFiles
        #expect(allUsageFiles.count >= 29, "Anti-false-green: expected >= 29 Usage Swift files across Core/Infra/App, got \(allUsageFiles.count)")

        var emojiViolations: [String] = []
        for fileURL in allUsageFiles {
            let source = try String(contentsOf: fileURL, encoding: .utf8)
            for (index, line) in source.components(separatedBy: .newlines).enumerated() {
                for scalar in line.unicodeScalars where isForbiddenEmojiScalar(scalar) {
                    emojiViolations.append("\(fileURL.lastPathComponent):\(index + 1) U+\(String(scalar.value, radix: 16, uppercase: true))")
                }
            }
        }

        let l10nURL = repoRoot.appendingPathComponent("Sources/HimalayaApp/Localization/L10n.swift")
        let l10nSource = try String(contentsOf: l10nURL, encoding: .utf8)
        let startMarker = "// MARK: - Usage & Dynamic Pricing"
        let endMarker = "// MARK: - Proxy Sentinel Monitor & Leak Guard"
        let startRange = try #require(l10nSource.range(of: startMarker), "Anti-false-green: L10n.swift must contain Usage start marker")
        let endRange = try #require(l10nSource.range(of: endMarker), "Anti-false-green: L10n.swift must contain Proxy Sentinel marker following Usage")
        #expect(startRange.lowerBound < endRange.lowerBound)
        let usageL10nSlice = String(l10nSource[startRange.lowerBound..<endRange.lowerBound])
        #expect(usageL10nSlice.count > 80_000, "Anti-false-green: L10n Usage section must be non-empty")

        for (index, line) in usageL10nSlice.components(separatedBy: .newlines).enumerated() {
            for scalar in line.unicodeScalars where isForbiddenEmojiScalar(scalar) {
                emojiViolations.append("L10n.swift(usage+\(index + 1)) U+\(String(scalar.value, radix: 16, uppercase: true))")
            }
        }
        #expect(emojiViolations.isEmpty, "Usage Atelier zero-Emoji contract violated: \(emojiViolations.prefix(10).joined(separator: ", "))")

        // 2. Usage UI custom controls focus-ring pairing (direct .focusEffectDisabled() + shared UsageAtelierInteractiveButton / UsageCompactSegmentedBar call sites)
        let primitivesURL = repoRoot.appendingPathComponent("Sources/HimalayaApp/Features/Usage/UsageAtelierPrimitives.swift")
        let primitivesCode = nonCommentLines(in: try String(contentsOf: primitivesURL, encoding: .utf8)).map(\.text).joined(separator: "\n")
        #expect(
            primitivesCode.contains(".focusEffectDisabled()") && primitivesCode.contains("HimalayaFocusRing("),
            "UsageAtelierPrimitives.swift must pair .focusEffectDisabled() with HimalayaFocusRing("
        )

        var usageFocusDisabledFiles = 0
        var usageFocusDisabledTotal = 0
        var focusViolations: [String] = []
        for fileURL in usageAppFiles {
            let name = fileURL.lastPathComponent
            let source = try String(contentsOf: fileURL, encoding: .utf8)
            let codeOnly = nonCommentLines(in: source).map(\.text).joined(separator: "\n")
            let disabledCount = codeOnly.components(separatedBy: ".focusEffectDisabled()").count - 1
            if disabledCount > 0 {
                let ringCount = codeOnly.components(separatedBy: "HimalayaFocusRing(").count - 1
                if ringCount < disabledCount {
                    focusViolations.append("\(name): \(disabledCount) .focusEffectDisabled() vs \(ringCount) HimalayaFocusRing(")
                }
            }
            let sharedControlSites: Int
            if name == "UsageAtelierPrimitives.swift" {
                sharedControlSites = 0
            } else {
                let sharedBtnCount = codeOnly.components(separatedBy: "UsageAtelierInteractiveButton(").count - 1
                let sharedSegCount = codeOnly.components(separatedBy: "UsageCompactSegmentedBar(").count - 1
                sharedControlSites = sharedBtnCount + sharedSegCount
            }
            let totalFileSites = disabledCount + sharedControlSites
            guard totalFileSites > 0 else { continue }
            usageFocusDisabledFiles += 1
            usageFocusDisabledTotal += totalFileSites
        }
        #expect(usageFocusDisabledFiles >= 7, "Anti-false-green: expected >= 7 Usage UI files with custom focusable controls, got \(usageFocusDisabledFiles)")
        #expect(usageFocusDisabledTotal >= 20, "Anti-false-green: expected >= 20 focus-ring-paired control sites across Usage UI, got \(usageFocusDisabledTotal)")
        #expect(focusViolations.isEmpty, "Usage focus-ring pairing violated: \(focusViolations.joined(separator: "; "))")

        // 3. Direct runtime contract checks on UsageExploreGridLayoutMachine, UsageCustomDateDraftMachine,
        //    UsageDebouncedSearchMachine, and UsageHitstopConfirmationMachine
        #expect(UsageExploreGridLayoutMachine.breakpoint == 820.0)
        #expect(UsageExploreGridLayoutMachine.hysteresisHalfBand == 7.0)
        #expect(UsageExploreGridLayoutMachine.unmeasured.isSingleColumn)
        #expect(!UsageExploreGridLayoutMachine.unmeasured.isTwoColumn)
        #expect(UsageExploreGridLayoutMachine.next(from: .unmeasured, width: 820) == .twoColumn)
        #expect(UsageExploreGridLayoutMachine.next(from: .unmeasured, width: 819) == .singleColumn)
        #expect(UsageExploreGridLayoutMachine.next(from: .twoColumn, width: 813) == .twoColumn)
        #expect(UsageExploreGridLayoutMachine.next(from: .twoColumn, width: 812) == .singleColumn)
        #expect(UsageExploreGridLayoutMachine.next(from: .singleColumn, width: 826) == .singleColumn)
        #expect(UsageExploreGridLayoutMachine.next(from: .singleColumn, width: 827) == .twoColumn)

        var draft = UsageCustomDateDraftMachine()
        _ = draft.transition(.open(seedStartDay: "2026-12-01", seedEndDay: "2026-12-05", maxDay: "2026-12-06"))
        #expect(draft.canCommit)
        _ = draft.transition(.updateStartDay("2026-12-06", maxDay: "2026-12-06"))
        #expect(!draft.canCommit)
        #expect(draft.validation == .invalidStartAfterEnd)
        #expect(draft.transition(.commit(maxDay: "2026-12-06")) == [.none])
        _ = draft.transition(.updateStartDay("2026-12-01", maxDay: "2026-12-06"))
        _ = draft.transition(.updateEndDay("2026-12-09", maxDay: "2026-12-06"))
        #expect(!draft.canCommit)
        #expect(draft.validation == .invalidFutureDate)
        #expect(draft.transition(.commit(maxDay: "2026-12-06")) == [.none])
        _ = draft.transition(.cancel)
        #expect(!draft.isOpen)

        #expect(UsageDebouncedSearchMachine.debounceMs == 150)
        var search = UsageDebouncedSearchMachine()
        let searchE1 = search.transition(.queryChanged("opus"))
        #expect(searchE1 == [.scheduleDebounce(query: "opus", generation: 1, delayMs: 150)])
        let searchE2 = search.transition(.queryChanged("gemini"))
        #expect(searchE2 == [.cancelDebounce, .scheduleDebounce(query: "gemini", generation: 2, delayMs: 150)])
        #expect(search.transition(.debounceFired(generation: 1)) == [.none])
        #expect(search.transition(.clear) == [.cancelDebounce, .clearAppliedQuery])
        #expect(search.isIdle)

        #expect(UsageHitstopConfirmationMachine.hitstopDurationMs == 900)
        #expect(UsageHitstopTarget.allCases.count == 8)
        var hitstop = UsageHitstopConfirmationMachine()
        _ = hitstop.transition(.trigger(.copySessionID))
        let firstGen = try #require(hitstop.phase.activeGeneration)
        _ = hitstop.transition(.trigger(.copyRequestJSON))
        let secondGen = try #require(hitstop.phase.activeGeneration)
        #expect(secondGen > firstGen)
        _ = hitstop.transition(.timerFired(generation: firstGen))
        #expect(hitstop.phase.isConfirmed(.copyRequestJSON))
        _ = hitstop.transition(.timerFired(generation: secondGen))
        #expect(hitstop.phase == .idle)
    }

    @Test("Fixed-height anti-flicker sheet chrome, isolated segmented control animation, keyboard-only focus origin whitelist, standardized LaunchArgumentsSheet, and bespoke full-width Usage range calendar")
    @MainActor
    func verifySheetStabilityFocusWhitelistAndStandardizedControls() throws {
        // 1. Fixed sheet dimensions eliminate macOS sheet window resize flicker
        #expect(HimalayaSheetSize.standard.height == 460)
        #expect(HimalayaSheetSize.standard.minHeight == HimalayaSheetSize.standard.maxHeight)
        #expect(HimalayaSheetSize.editor.height == 580)
        #expect(HimalayaSheetSize.editor.minHeight == HimalayaSheetSize.editor.maxHeight)

        // 2. Focus origin whitelist prevents phantom blue focus ring on window activation / sheet close / mouse events
        #expect(HimalayaFocusOrigin.isKeyboardFocusEvent(.keyDown) == true)
        #expect(HimalayaFocusOrigin.isKeyboardFocusEvent(.keyUp) == true)
        #expect(HimalayaFocusOrigin.isKeyboardFocusEvent(nil) == false)
        #expect(HimalayaFocusOrigin.isKeyboardFocusEvent(.appKitDefined) == false)
        #expect(HimalayaFocusOrigin.isKeyboardFocusEvent(.systemDefined) == false)
        #expect(HimalayaFocusOrigin.isKeyboardFocusEvent(.mouseMoved) == false)
        #expect(HimalayaFocusOrigin.isKeyboardFocusEvent(.leftMouseDown) == false)
        #expect(HimalayaFocusOrigin.isKeyboardFocusEvent(.leftMouseUp) == false)
        #expect(HimalayaFocusOrigin.isKeyboardFocusEvent(.scrollWheel) == false)
        #expect(HimalayaFocusOrigin.isKeyboardFocusEvent(nil, voiceOverEnabled: true) == true)

        // 3. HimalayaSegmentedControl must not wrap selection binding in global withAnimation
        let segmentedSource = try String(
            contentsOf: repoRoot.appendingPathComponent("Sources/HimalayaDesign/Components/HimalayaSegmentedControl.swift"),
            encoding: .utf8
        )
        #expect(!segmentedSource.contains("withAnimation("), "HimalayaSegmentedControl must scope animation locally to avoid leaking spring transitions into downstream forms/sheets")

        // 4. LaunchArgumentsSheet uses standard HimalayaSegmentedControl and zero RadialGradient wash
        let launchSheetSource = try String(
            contentsOf: repoRoot.appendingPathComponent("Sources/HimalayaApp/Features/Antigravity/LaunchArgumentsSheet.swift"),
            encoding: .utf8
        )
        #expect(launchSheetSource.contains("HimalayaSegmentedControl("), "LaunchArgumentsSheet must adopt standard HimalayaSegmentedControl for tabs")
        #expect(!launchSheetSource.contains("SpatialUnderlineTabButton"), "LaunchArgumentsSheet must remove non-standard underline tab button")
        #expect(!launchSheetSource.contains("RadialGradient("), "LaunchArgumentsSheet must not paint muddy RadialGradient washes over canvas")

        // 5. UsageRootHeaderControls custom date popover renders bespoke full-width range calendar (no legacy boxed graphical DatePicker)
        let usageHeaderSource = try String(
            contentsOf: repoRoot.appendingPathComponent("Sources/HimalayaApp/Features/Usage/UsageRootHeaderControls.swift"),
            encoding: .utf8
        )
        #expect(usageHeaderSource.contains("UsageCustomDateRangeCalendarCard("), "UsageCustomDatePopoverCard must render bespoke full-width range calendar")
        #expect(usageHeaderSource.contains("UsageCustomDateCalendarHelper.buildMonthGrid("), "UsageCustomDatePopoverCard must build deterministic 6x7 month grid")
        #expect(!usageHeaderSource.contains(".datePickerStyle(.graphical)"), "UsageCustomDatePopoverCard must not embed boxed legacy graphical DatePicker")

        // 6. ReleaseNotesSheet adopts HimalayaSheetChrome, LeadingIndicatorSlot, and @Sendable ForEach
        let releaseNotesSheetSource = try String(
            contentsOf: repoRoot.appendingPathComponent("Sources/HimalayaApp/Features/Settings/ReleaseNotesSheet.swift"),
            encoding: .utf8
        )
        #expect(releaseNotesSheetSource.contains("HimalayaSheetChrome("), "ReleaseNotesSheet must adopt HimalayaSheetChrome")
        #expect(releaseNotesSheetSource.contains("LeadingIndicatorSlot("), "ReleaseNotesSheet must use 150ms-gated LeadingIndicatorSlot")
        #expect(releaseNotesSheetSource.contains("{ @Sendable "), "ReleaseNotesSheet must use @Sendable ForEach closures")
    }

    @Test("Compute & Design decorative overlays disable hit-testing, ComputeStageCardView isolates footer transitions, and hidden toast panel ignores mouse events")
    func verifyDecorativeOverlaysHitTestingAndComputeStageCardContracts() throws {
        // 1. Anti-false-green scan: every decorative .overlay(...) in Compute views and HimalayaDesign components disables hit-testing
        let scanDirs = [
            repoRoot.appendingPathComponent("Sources/HimalayaApp/Features/Compute"),
            repoRoot.appendingPathComponent("Sources/HimalayaDesign/Components")
        ]
        var scannedFileCount = 0
        var verifiedOverlayCount = 0
        var violations: [String] = []

        for dir in scanDirs {
            let files = try swiftFiles(in: dir)
            scannedFileCount += files.count
            for file in files {
                let source = try String(contentsOf: file, encoding: .utf8)
                let lines = source.components(separatedBy: .newlines)
                for index in lines.indices {
                    let line = lines[index]
                    let trimmed = line.trimmingCharacters(in: .whitespaces)
                    if trimmed.hasPrefix("//") || trimmed.hasPrefix("/*") || trimmed.hasPrefix("*") {
                        continue
                    }
                    let isOverlayModifier = line.contains(".overlay(")
                        || trimmed.hasPrefix(".overlay {")
                        || line.contains(/[\)\]\w]\.overlay\s*\{/)
                    guard isOverlayModifier else { continue }
                    verifiedOverlayCount += 1
                    let end = min(lines.count, index + 14)
                    let window = lines[index..<end].joined(separator: "\n")
                    if !window.contains("allowsHitTesting(false)") {
                        violations.append("\(file.lastPathComponent):\(index + 1): \(trimmed)")
                    }
                }
            }
        }
        #expect(scannedFileCount >= 15, "Anti-false-green: expected >= 15 Compute & Design Swift files, scanned \(scannedFileCount)")
        #expect(verifiedOverlayCount >= 25, "Anti-false-green: expected >= 25 decorative .overlay sites, found \(verifiedOverlayCount)")
        #expect(violations.isEmpty, "Decorative .overlay modifiers must disable hit-testing to prevent transparent hit-test interception: \(violations.joined(separator: "; "))")

        // 2. ComputeStageCardView specific contracts: border hit-test off, body-scoped animation (never cross-fading stageFooter buttons), real waitTotalSeconds, isLoading + ⌘↩ scent
        let stageCardSource = try String(
            contentsOf: repoRoot.appendingPathComponent("Sources/HimalayaApp/Features/Compute/ComputeStageCardView.swift"),
            encoding: .utf8
        )
        #expect(
            stageCardSource.contains(".overlay(stageShape.strokeBorder(HimalayaColor.borderSubtle(isDark, increasedContrast: increasedContrast), lineWidth: 1).allowsHitTesting(false))"),
            "ComputeStageCardView card border overlay must explicitly disable hit-testing"
        )
        let cardBodyBlock = try #require(
            structBlock(named: "var body: some View", in: stageCardSource),
            "Anti-false-green: ComputeStageCardView.body must exist"
        )
        let footerRange = try #require(cardBodyBlock.range(of: "stageFooter("))
        let animationRange = try #require(cardBodyBlock.range(of: ".animation(HimalayaMotion.standard(reduceMotion: reduceMotion), value: viewModel.pipelineMachine.state)"))
        #expect(
            animationRange.upperBound < footerRange.lowerBound,
            "Pipeline state animation must be scoped to stageBody (before stageFooter) so exiting Cancel and entering Apply Now buttons never overlap"
        )
        #expect(
            stageCardSource.contains("viewModel.sniperWaitTotalSeconds"),
            "ComputeSniperProgressBlock must consume actual sniperWaitTotalSeconds instead of hardcoded cadence.baseSeconds"
        )
        let activeFooterBlock = try #require(
            structBlock(named: "private func activeSniperFooter(isAttempting: Bool) -> some View", in: stageCardSource),
            "Anti-false-green: activeSniperFooter must exist"
        )
        #expect(activeFooterBlock.contains("isLoading: isAttempting"), "Apply Now button must forward isLoading: isAttempting for immediate probing feedback")
        #expect(activeFooterBlock.contains(".help(isCompact ? \"\" : \"⌘↩\")"), "Apply Now button must surface ⌘↩ keyboard shortcut hint")

        // 2b. M1 regression: failedBody and case .sessionLost, .failed footer must route .armed to armedSniperBody / sniperScheduleEditFooter before .waiting/.probing
        let failedBodyBlock = try #require(
            structBlock(named: "private func failedBody(reason: ColabPipelineFailureReason, isDark: Bool) -> some View", in: stageCardSource),
            "Anti-false-green: failedBody must exist"
        )
        let failedArmedRange = try #require(failedBodyBlock.range(of: "if sniperState.isArmed"))
        let failedWaitingRange = try #require(failedBodyBlock.range(of: "else if sniperState.isWaiting || sniperState.isProbing"))
        #expect(failedArmedRange.upperBound < failedWaitingRange.lowerBound, "failedBody must handle .armed before .waiting/.probing")
        #expect(failedBodyBlock.contains("armedSniperBody("), "failedBody must render armedSniperBody when daily/scheduled sniper is armed")
        #expect(!failedBodyBlock.contains("if sniperState.isActive"), "failedBody must not lump .armed into activeSniperBody via isActive")

        let stageFooterBlock = try #require(
            structBlock(named: "private func stageFooter(isDark: Bool, idleReadiness: ComputeSlotStageReadiness?) -> some View", in: stageCardSource),
            "Anti-false-green: stageFooter must exist"
        )
        let failedFooterAnchor = try #require(stageFooterBlock.range(of: "case .sessionLost, .failed:"))
        let failedFooterSlice = String(stageFooterBlock[failedFooterAnchor.lowerBound...])
        let footerArmedRange = try #require(failedFooterSlice.range(of: "if sniperState.isArmed"))
        let footerWaitingRange = try #require(failedFooterSlice.range(of: "else if sniperState.isWaiting || sniperState.isProbing"))
        #expect(footerArmedRange.upperBound < footerWaitingRange.lowerBound, "failed/sessionLost footer must handle .armed before .waiting/.probing")
        #expect(failedFooterSlice.contains("sniperScheduleEditFooter("), "failed/sessionLost footer must render sniperScheduleEditFooter when armed")
        #expect(!failedFooterSlice.contains("isActive"), "failed/sessionLost footer must not lump .armed into activeSniperFooter via isActive")

        // 3. HimalayaToast hidden panel fail-closed mouse pass-through
        let toastSource = try String(
            contentsOf: repoRoot.appendingPathComponent("Sources/HimalayaDesign/Components/HimalayaToast.swift"),
            encoding: .utf8
        )
        let toastHideBlock = try #require(
            structBlock(named: "func hide()", in: toastSource),
            "Anti-false-green: ToastPanelController.hide() must exist"
        )
        #expect(toastHideBlock.contains("panel.ignoresMouseEvents = true"), "Hidden toast panel must disable mouse events so bottom-right workspace buttons can never be blocked")
        #expect(toastSource.contains("guard !center.visibleItems.isEmpty else"), "ToastPanelController.presentOrUpdate() must fail-closed to hide() when visibleItems is empty")
    }

    @Test("Phase 4 Multi-Slot UI Contracts: non-blocking external takeover, unlocked multi-account Config Center, a11y on icon buttons, optional Named Tunnel token hygiene, DisplayLink-safe slot strip, and zero unused Phase 4 L10n keys")
    func verifyPhase4MultiSlotComputeUIContracts() throws {
        // 1. ComputeExternalBillingStrip: takeover NEVER disabled by sibling isPipelineBusy and routes to takeoverExternalSessionAsNewSlot
        let externalStripSource = try String(
            contentsOf: repoRoot.appendingPathComponent("Sources/HimalayaApp/Features/Compute/ComputeExternalBillingStrip.swift"),
            encoding: .utf8
        )
        #expect(!externalStripSource.contains("isPipelineBusy"), "ComputeExternalBillingStrip must NOT gate external takeover on sibling isPipelineBusy")
        #expect(externalStripSource.contains("takeoverExternalSessionAsNewSlot("), "ComputeExternalBillingStrip must invoke takeoverExternalSessionAsNewSlot")
        #expect(externalStripSource.contains("computeExternalTakeoverAsNewSlot"), "ComputeExternalBillingStrip must use multi-slot takeover wording")

        // 2. ComputeConfigCenterView & ComputeSheets: no isPipelineBusy gate blocking account switching/adding; strong per-account active-slot protection on removal
        let configCenterSource = try String(
            contentsOf: repoRoot.appendingPathComponent("Sources/HimalayaApp/Features/Compute/ComputeConfigCenterView.swift"),
            encoding: .utf8
        )
        let accountRowBlock = try #require(
            structBlock(named: "private struct ComputeAccountRow: View", in: configCenterSource),
            "Anti-false-green: ComputeAccountRow must exist"
        )
        #expect(!accountRowBlock.contains("isPipelineBusy"), "ComputeAccountRow must NOT disable account actions with legacy isPipelineBusy")
        #expect(accountRowBlock.contains("computeAccountNewSlotAction"), "ComputeAccountRow must expose per-account New Slot action")
        #expect(configCenterSource.contains("computeConfigQuickTunnelNote"), "Keys pane must reflect pure Quick Tunnel architecture")

        let sheetsSource = try String(
            contentsOf: repoRoot.appendingPathComponent("Sources/HimalayaApp/Features/Compute/ComputeSheets.swift"),
            encoding: .utf8
        )
        let switchSheetBlock = try #require(
            structBlock(named: "struct ComputeSwitchAccountSheet: View", in: sheetsSource),
            "Anti-false-green: ComputeSwitchAccountSheet must exist"
        )
        #expect(!switchSheetBlock.contains("pipelineMachine.isBusy"), "ComputeSwitchAccountSheet must NOT block account switching while sibling slot runs")
        let removeSheetBlock = try #require(
            structBlock(named: "struct ComputeRemoveAccountSheet: View", in: sheetsSource),
            "Anti-false-green: ComputeRemoveAccountSheet must exist"
        )
        #expect(!removeSheetBlock.contains("pipelineMachine.isBusy"), "ComputeRemoveAccountSheet must NOT block unused account removal on selected slot busy")
        #expect(removeSheetBlock.contains("activeBlockingSlotTabs(forAccount:"), "ComputeRemoveAccountSheet must inspect per-account active blocking slots")
        #expect(removeSheetBlock.contains("armedSniperSlotTabs(forAccount:"), "ComputeRemoveAccountSheet must warn about armed snipers bound to that account")

        // 3. ComputeModuleView slot switcher: DisplayLink-safe ForEach over slotTabs, fail-closed canCloseDirectly, coyote grace, explicit a11y + help on icon controls
        let moduleViewSource = try String(
            contentsOf: repoRoot.appendingPathComponent("Sources/HimalayaApp/Features/Compute/ComputeModuleView.swift"),
            encoding: .utf8
        )
        let switcherBlock = try #require(
            structBlock(named: "private struct ComputeSlotSwitcherBarView: View", in: moduleViewSource),
            "Anti-false-green: ComputeSlotSwitcherBarView must exist"
        )
        #expect(switcherBlock.contains("HimalayaScrollView(.horizontal"), "Slot switcher must use HimalayaScrollView (zero raw ScrollView)")
        #expect(switcherBlock.contains("ForEach(tabs) { @Sendable"), "Slot switcher ForEach must be @Sendable over Sendable ComputeSlotTabSnapshot")
        #expect(switcherBlock.contains("presentStopConfirmation(for:"), "Stopping a running slot from switcher must route through explicit stop confirmation")

        let tabPillBlock = try #require(
            structBlock(named: "private struct ComputeSlotTabPillView: View", in: moduleViewSource),
            "Anti-false-green: ComputeSlotTabPillView must exist"
        )
        #expect(tabPillBlock.contains("nonisolated init("), "ComputeSlotTabPillView must declare nonisolated init for DisplayLink safety")
        #expect(tabPillBlock.contains("tab.canCloseDirectly"), "Slot close affordance must gate strictly on tab.canCloseDirectly (fail-closed)")
        #expect(tabPillBlock.contains(".help(l10n.computeSlotCloseHelp)"), "Slot close icon button must expose .help")
        #expect(tabPillBlock.contains(".accessibilityLabel(l10n.computeSlotCloseAccessibility("), "Slot close icon button must expose .accessibilityLabel")

        let newSlotBtnBlock = try #require(
            structBlock(named: "private struct ComputeNewSlotActionButton: View", in: moduleViewSource),
            "Anti-false-green: ComputeNewSlotActionButton must exist"
        )
        #expect(newSlotBtnBlock.contains(".help(helpText)"), "New Slot button must expose .help")
        #expect(newSlotBtnBlock.contains(".accessibilityLabel("), "New Slot button must expose .accessibilityLabel")

        // 4. Optional Cloudflare Named Tunnel token stays strictly decoupled from preflight checks (.cfToken) and never leaks raw env/storage keys into UI or L10n
        let computeDir = repoRoot.appendingPathComponent("Sources/HimalayaApp/Features/Compute")
        let computeFiles = try swiftFiles(in: computeDir)
        let l10nSource = try String(
            contentsOf: repoRoot.appendingPathComponent("Sources/HimalayaApp/Localization/L10n.swift"),
            encoding: .utf8
        )
        #expect(configCenterSource.contains("optionalCloudflareTokenRow"), "Keys pane must expose optional Cloudflare Tunnel Token row to bypass Quick Tunnel 429 rate limits")
        let forbiddenComputeUITokens = ["CF_TUNNEL_TOKEN", "TUNNEL_TOKEN", "cloudflareTunnelToken", ".cfToken"]
        for file in computeFiles {
            let src = try String(contentsOf: file, encoding: .utf8)
            for token in forbiddenComputeUITokens {
                #expect(!src.contains(token), "\(file.lastPathComponent) must not expose raw secret or preflight token `\(token)`")
            }
        }
        for token in forbiddenComputeUITokens {
            #expect(!l10nSource.contains(token), "L10n.swift must not expose raw secret or preflight token `\(token)`")
        }

        // 5. Zero unused Phase 4 L10n keys (anti-dead-code guard)
        let phase4Marker = "// MARK: - Multi-Slot Cloud Compute (Phase 4)"
        let markerRange = try #require(
            l10nSource.range(of: phase4Marker),
            "Anti-false-green: L10n.swift must contain Phase 4 marker"
        )
        let phase4L10nSlice = String(l10nSource[markerRange.upperBound...])
        let declRegex = try NSRegularExpression(pattern: #"public (?:var|func) ([A-Za-z0-9_]+)"#)
        let nsSlice = phase4L10nSlice as NSString
        let matches = declRegex.matches(in: phase4L10nSlice, range: NSRange(location: 0, length: nsSlice.length))
        let phase4Keys = matches.map { nsSlice.substring(with: $0.range(at: 1)) }
        #expect(phase4Keys.count >= 30, "Anti-false-green: expected >= 30 Phase 4 L10n keys, found \(phase4Keys.count)")

        let appFiles = try swiftFilesRecursively(in: repoRoot.appendingPathComponent("Sources/HimalayaApp"))
            .filter { $0.lastPathComponent != "L10n.swift" }
        let combinedAppSource = try appFiles.map { try String(contentsOf: $0, encoding: .utf8) }.joined(separator: "\n")
        var unusedKeys: [String] = []
        for key in phase4Keys {
            if !combinedAppSource.contains(".\(key)") {
                unusedKeys.append(key)
            }
        }
        #expect(unusedKeys.isEmpty, "Every Phase 4 L10n key must be referenced in Sources/HimalayaApp: unused = \(unusedKeys.joined(separator: ", "))")

        // 6. Carbon Audit P1-1: Zero 1Hz telemetry observation leak (.menuBarSummary / .liveBilledCostCU) in MainWorkspaceRootView or ComputeModuleView
        let mainRootSource = try String(
            contentsOf: repoRoot.appendingPathComponent("Sources/HimalayaApp/App/MainWorkspaceRootView.swift"),
            encoding: .utf8
        )
        #expect(!mainRootSource.contains(".menuBarSummary"), "P1-1: MainWorkspaceRootView must NOT read .menuBarSummary (triggers 1Hz root-window invalidation)")
        #expect(!mainRootSource.contains(".liveBilledCostCU"), "P1-1: MainWorkspaceRootView must NOT read .liveBilledCostCU")
        #expect(mainRootSource.contains("computeViewModel.sidebarActiveSlotCount"), "P1-1: MainWorkspaceRootView must use telemetry-free sidebarActiveSlotCount")
        #expect(!moduleViewSource.contains(".menuBarSummary"), "P1-1: ComputeModuleView must NOT read .menuBarSummary (triggers 1Hz full-module invalidation)")
        #expect(!moduleViewSource.contains(".liveBilledCostCU"), "P1-1: ComputeModuleView must NOT read .liveBilledCostCU")
        #expect(moduleViewSource.contains("viewModel.totalActiveRateCUPerHour"), "P1-1: ComputeModuleView must use telemetry-free totalActiveRateCUPerHour")

        // 7. Carbon Audit P2-1: ComputeSlotTabPillView contextMenu prioritizes non-destructive cancel ahead of destructive stop
        let cancelMenuRange = try #require(tabPillBlock.range(of: "else if tab.canCancelWithoutStopConfirmation"))
        let stopMenuRange = try #require(tabPillBlock.range(of: "else if tab.isBilling && !tab.isHandedOff"))
        #expect(cancelMenuRange.upperBound < stopMenuRange.lowerBound, "P2-1: .reattaching cancel must precede destructive stop in slot context menu")

        // 8. Carbon Audit P2-2: ComputeRemoveAccountSheet renders fallback red callout for hasBlockingSlots ahead of amber sniper warning
        let blockingFallbackRange = try #require(removeSheetBlock.range(of: "else if hasBlockingSlots"))
        let sniperWarnRange = try #require(removeSheetBlock.range(of: "else if !armedSnipers.isEmpty"))
        #expect(blockingFallbackRange.upperBound < sniperWarnRange.lowerBound, "P2-2: hasBlockingSlots red callout must precede amber sniper warning")
    }

    @Test("Wave B2 100x UI/Perf/UX/A11y Contracts: zero stageUXMachine reads in views, zero CGFloat onGeometryChange in Compute, 412 single CTA, kinsoku zero-orphan punctuation, 0pt tabs, honest multi-account capsule, inline default switch, and WCAG AAA dark Alpenglow contrast")
    func verifyWaveB2UIAndPerfContracts() throws {
        // 1. Zero `stageUXMachine` reads in ANY SwiftUI view under Sources/HimalayaApp (only ComputeViewModel owns it)
        let appSwiftFiles = try swiftFilesRecursively(in: repoRoot.appendingPathComponent("Sources/HimalayaApp"))
            .filter { $0.lastPathComponent != "ComputeViewModel.swift" }
        #expect(appSwiftFiles.count >= 20, "Anti-vacuous: expected >= 20 Swift files under Sources/HimalayaApp")
        for file in appSwiftFiles {
            let src = try String(contentsOf: file, encoding: .utf8)
            #expect(!src.contains("stageUXMachine"), "\(file.lastPathComponent) must NOT read stageUXMachine (use fine-grained isCompactLayout/activePopoverToken/isBalanceHoverVisible/activeHitstopPhase)")
        }

        // 2. Zero `onGeometryChange(for: CGFloat.self)` across ALL Compute views + positive enum-typed checks
        let computeDir = repoRoot.appendingPathComponent("Sources/HimalayaApp/Features/Compute")
        let computeFiles = try swiftFiles(in: computeDir)
        #expect(computeFiles.count >= 8, "Anti-vacuous: expected >= 8 Compute Swift files")
        for file in computeFiles {
            let src = try String(contentsOf: file, encoding: .utf8)
            #expect(!src.contains("onGeometryChange(for: CGFloat.self)"), "\(file.lastPathComponent) must NOT subscribe to pixel-level onGeometryChange(for: CGFloat.self)")
        }

        let moduleSource = try String(contentsOf: computeDir.appendingPathComponent("ComputeModuleView.swift"), encoding: .utf8)
        let stageSource = try String(contentsOf: computeDir.appendingPathComponent("ComputeStageCardView.swift"), encoding: .utf8)
        let sentenceSource = try String(contentsOf: computeDir.appendingPathComponent("SentenceFlowLayout.swift"), encoding: .utf8)
        let sharedSource = try String(contentsOf: computeDir.appendingPathComponent("ComputeSharedPrimitives.swift"), encoding: .utf8)
        let configSource = try String(contentsOf: computeDir.appendingPathComponent("ComputeConfigCenterView.swift"), encoding: .utf8)
        let sheetsSource = try String(contentsOf: computeDir.appendingPathComponent("ComputeSheets.swift"), encoding: .utf8)
        let browserSource = try String(contentsOf: computeDir.appendingPathComponent("ComputeModelBrowserSheet.swift"), encoding: .utf8)

        #expect(moduleSource.contains("viewModel.isCompactLayout"))
        #expect(moduleSource.contains(".onGeometryChange(for: ComputeWidthZone.self)"))
        #expect(stageSource.contains("viewModel.activeHitstopPhase.isCopyConfirmed"))
        #expect(stageSource.contains("viewModel.selectedSlotStageReadiness"))
        #expect(sentenceSource.contains("viewModel.activeHitstopPhase.isPresetFlashActive"))
        #expect(sharedSource.contains("viewModel.activePopoverToken == token"))
        #expect(browserSource.contains(".onGeometryChange(for: ComputeModelBrowserWidthBand.self)"))

        // 3. Honest multi-account balance capsule (no single-account badge on all-account sum, excludes expired accounts, never false-expires unsynced valid accounts, distinguishes managed vs external burn, a11y + focus ring)
        let balanceCapsuleBlock = try #require(structBlock(named: "private var balanceCapsuleTrigger: some View", in: moduleSource))
        #expect(balanceCapsuleBlock.contains("accounts.filter { !$0.isExpired }"), "Multi-account total must exclude expired accounts' stale lastKnownBalanceCU")
        #expect(balanceCapsuleBlock.contains("(validAccounts.isEmpty && anyExpired) ? l10n.computeBalanceExpired : \"—\""), "Unsynced valid accounts must not be masked as Expired")
        #expect(balanceCapsuleBlock.contains("HimalayaIcon(\"person.2.fill\""), "Multi-account capsule must use aggregate icon instead of single-account badge")
        #expect(balanceCapsuleBlock.contains(".himalayaKeyboardFocusRing(shape: capsuleShape)"))
        #expect(balanceCapsuleBlock.contains(".accessibilityLabel(accessibilitySummary)"))
        #expect(moduleSource.contains("computeBalanceManagedBurnLabel") && moduleSource.contains("computeBalanceExternalBurnLabel"))

        // 4. Zero-shift (0pt) tab bar with ScrollViewReader auto-scroll, distinct .stopping label, safe scoped shortcuts (never hijacking ⌘W on active slots or leaking over popovers), a11y traits & focus rings
        let switcherBlock = try #require(structBlock(named: "private struct ComputeSlotSwitcherBarView: View", in: moduleSource))
        #expect(switcherBlock.contains("ScrollViewReader { scrollProxy in"), "Slot switcher must auto-scroll selected slot into view at narrow widths")
        #expect(switcherBlock.contains(".id(tab.id)"))
        #expect(switcherBlock.contains("scrollProxy.scrollTo("))

        let tabPillBlock = try #require(structBlock(named: "private struct ComputeSlotTabPillView: View", in: moduleSource))
        #expect(tabPillBlock.contains("if tab.canCloseDirectly {"), "Closable tabs must always reserve fixed trailing close slot for 0pt hover shift")
        #expect(tabPillBlock.contains(".opacity(showCloseAffordance ? 1.0 : 0.34)"), "Closable tabs must keep balanced subtle resting close affordance at 0pt shift")
        #expect(tabPillBlock.contains(".accessibilityAddTraits(tab.isSelected ? .isSelected : [])"))
        #expect(tabPillBlock.contains("if tab.isStopping {"))
        #expect(tabPillBlock.contains("l10n.computeSlotMetaStopping"))
        let configHeaderBtnBlock = try #require(structBlock(named: "private struct ComputeConfigHeaderButton: View", in: moduleSource))
        #expect(configHeaderBtnBlock.contains(".himalayaKeyboardFocusRing(shape: shape)"))
        let shortcutHooksBlock = try #require(structBlock(named: "private var workspaceShortcutHooks: some View", in: moduleSource))
        #expect(shortcutHooksBlock.contains("viewModel.activePopoverToken == nil"))
        #expect(shortcutHooksBlock.contains("!viewModel.isBalanceHoverVisible"))
        #expect(shortcutHooksBlock.contains("if canCloseSelectedIdleSlot {"), "⌘W must ONLY mount when selected slot is idle/closeable so native macOS Close Window is never hijacked")
        #expect(shortcutHooksBlock.contains(".keyboardShortcut(\"t\", modifiers: .command)"))
        #expect(shortcutHooksBlock.contains(".keyboardShortcut(\"w\", modifiers: .command)"))
        #expect(shortcutHooksBlock.contains("viewModel.closeSelectedSlotIfIdle()"))
        #expect(shortcutHooksBlock.contains("viewModel.selectNextSlot()"))
        #expect(shortcutHooksBlock.contains("viewModel.selectPreviousSlot()"))
        #expect(sentenceSource.contains("let isSlotAccountExpired = (slotAccount?.isExpired == true)"), "Sentence account pill must exclude expired account stale balance")
        #expect(sentenceSource.contains("l10n.computeBalanceExpired"))

        // 5. HTTP 412 single primary CTA, hidden sniper/duplicate error bar, standby busy-account hint, coding agent error feedback, natural sniper flow, VRAM legend border, SSH URL dedup
        let failedBodyBlock = try #require(structBlock(named: "private func failedBody(reason: ColabPipelineFailureReason, isDark: Bool) -> some View", in: stageSource))
        #expect(failedBodyBlock.contains("if let ctx412, is412Concurrency {"))
        #expect(failedBodyBlock.contains("if reason.supportsAutoRetry && !is412Concurrency"))
        let stageFooterBlock = try #require(structBlock(named: "private func stageFooter(isDark: Bool, idleReadiness: ComputeSlotStageReadiness?) -> some View", in: stageSource))
        #expect(stageFooterBlock.contains("let is412Concurrency = (viewModel.concurrencyLimit412Context?.isLikelyConcurrencyLimit == true)"))
        #expect(stageSource.contains("standbyBusyAccountHintLine(hint:"))
        #expect(stageSource.contains("viewModel.codingAgentOwnershipErrorSlotID"))
        #expect(stageSource.contains("ComputeLeadingTrailingFlowLayout"))
        #expect(stageSource.contains("ComputeProportionalBarLayout"))
        #expect(stageSource.contains("borderColor: HimalayaColor.borderControl(isDark)"))
        #expect(stageSource.contains("let isSSHShownInHero = (phase == .connected && !viewModel.isUsingCloudflareAsPrimaryEndpoint)"))

        // 6. Config Center per-account health, Default badge, de-modalized inline default switch + conditional sniper warning in ComputeSwitchAccountSheet
        #expect(!configSource.contains("account.isActive ? status : nil"), "Non-default accounts must display independent health/expired status")
        #expect(configSource.contains("viewModel.switchDefaultAccountInline(to:"))
        #expect(configSource.contains("l10n.computeAccountDefaultBadge"))
        #expect(configSource.contains("l10n.computeSetDefaultAccountAction"))
        #expect(sheetsSource.contains("unboundArmedSniperSlotsAffectingDefaultSwitch()"))

        // 7. ComputeModelBrowserSheet virtualization (Section directly inside LazyVStack) + single evaluateModelSwap in body
        let localSectionBlock = try #require(structBlock(named: "private func localSectionBlock(", in: browserSource))
        #expect(localSectionBlock.contains("Section {"), "localSectionBlock must emit Section directly inside LazyVStack (no eager VStack wrapper)")
        let browserBodyBlock = try #require(structBlock(named: "var body: some View", in: browserSource))
        let evalCountInBody = browserBodyBlock.components(separatedBy: "viewModel.evaluateModelSwap(").count - 1
        #expect(evalCountInBody == 1, "ComputeModelBrowserSheet.body must invoke evaluateModelSwap at most once (found \(evalCountInBody))")

        // 8. Theme.swift dark Alpenglow increasedContrast WCAG AAA contrast ratio (>= 8.8:1)
        let normalDarkAlpenglow = HimalayaTheme(palette: .alpenglow, colorScheme: .dark, increasedContrast: false)
        let highContrastDarkAlpenglow = HimalayaTheme(palette: .alpenglow, colorScheme: .dark, increasedContrast: true)
        #expect(normalDarkAlpenglow.accentForeground != highContrastDarkAlpenglow.accentForeground)
        let bgRGB = try #require(NSColor(highContrastDarkAlpenglow.accent).usingColorSpace(.sRGB))
        let fgRGB = try #require(NSColor(highContrastDarkAlpenglow.accentForeground).usingColorSpace(.sRGB))
        func relativeLuminance(_ c: NSColor) -> Double {
            func lin(_ ch: CGFloat) -> Double {
                let v = Double(ch)
                return v <= 0.03928 ? (v / 12.92) : pow((v + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * lin(c.redComponent) + 0.7152 * lin(c.greenComponent) + 0.0722 * lin(c.blueComponent)
        }
        let l1 = max(relativeLuminance(bgRGB), relativeLuminance(fgRGB))
        let l2 = min(relativeLuminance(bgRGB), relativeLuminance(fgRGB))
        let contrastRatio = (l1 + 0.05) / (l2 + 0.05)
        #expect(contrastRatio >= 8.8, "Dark Alpenglow increasedContrast primary foreground contrast must be >= 8.8:1 (got \(String(format: "%.2f", contrastRatio)):1)")

        // 9. 5-locale L10n checks: localized agent owner badge, distinct stopping copy, zero emoji
        for lang in [AppLanguage.en, .zhHans, .zhHant, .ja, .de] {
            let l10n = L10n(lang)
            #expect(l10n.computeSlotAgentOwnerBadge != "Agents", "computeSlotAgentOwnerBadge must be localized for \(lang)")
            #expect(l10n.computeSlotMetaStopping != l10n.computeSlotMetaStarting, "Stopping label must differ from starting label for \(lang)")
            let waveB2Strings = [
                l10n.computeSlotMetaStopping,
                l10n.computeSlotAgentOwnerBadge,
                l10n.computeBalanceManagedBurnLabel,
                l10n.computeBalanceExternalBurnLabel,
                l10n.computeBalanceMultiAccountSummary(validCount: 2, totalCount: 2),
                l10n.computeStandbyBusyAccountWarning(badge: "A", activeCount: 1),
                l10n.computeStandbySwitchAccountPill(badge: "B", balanceCU: 48.6),
                l10n.computeAccountDefaultBadge,
                l10n.computeSetDefaultAccountAction,
                l10n.computeSwitchAccountArmedSnipersWarning(slots: "LLM #2 (:8001)"),
                l10n.menuBarComputeSlotMetaSniping,
                l10n.menuBarComputeSlotMetaParked,
                l10n.menuBarComputeSlotMetaFailed,
                l10n.menuBarComputeSlotsOverflow(count: 2),
                l10n.menuBarComputeMultiSlotSummary(running: 0, stopping: 2, sniper: 0, parked: 0, totalRateCU: 0),
                l10n.menuBarComputeMultiSlotSummary(running: 2, stopping: 1, sniper: 2, parked: 0, totalRateCU: 26.2),
                l10n.computeAgentsOwnershipFailedFallback
            ]
            for text in waveB2Strings {
                #expect(!text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                for scalar in text.unicodeScalars {
                    let isEmoji = scalar.properties.isEmojiPresentation || (scalar.value >= 0x1F300 && scalar.value <= 0x1FAFF)
                    #expect(!isEmoji, "Unexpected emoji scalar U+\(String(scalar.value, radix: 16)) in Wave B2 L10n (\(lang)): \(text)")
                }
            }
        }
    }

    @Test("SentenceFlowLayout CJK Kinsoku punctuation gluing guarantees ZERO orphaned leading commas or periods across ZH/EN/JA/DE at narrow and regular widths")
    func verifySentenceFlowLayoutKinsokuZeroOrphanPunctuation() {
        let kinsokuStartChars: Set<Character> = ["，", "。", ",", ".", "、", "：", "；", ":", ";"]
        var multiLineCasesVerified = 0

        for lang in [AppLanguage.zhHans, .en, .ja, .de] {
            let l10n = L10n(lang)
            // Build realistic sentence token stream matching ComputeSentenceComposerView (with leading kinsoku split)
            var tokens: [(text: String, width: CGFloat, gluesToPrevious: Bool)] = []
            func appendConnector(_ raw: String) {
                let parts = SentenceFlowLayout.splitLeadingKinsokuPunctuation(raw)
                if let p = parts.gluedPunctuation {
                    tokens.append((p, max(8, CGFloat(p.count) * 10), true))
                }
                if let r = parts.remainder {
                    tokens.append((r, max(16, CGFloat(r.count) * 14), false))
                }
            }
            func appendPill(_ label: String) {
                tokens.append((label, max(54, CGFloat(label.count) * 11 + 28), false))
            }

            appendConnector(l10n.computeSentenceUse)
            appendPill("\(l10n.computeAccountBadgeShort("A")) · 92.4 CU")
            appendConnector(l10n.computeSentenceAccountConnector)
            appendPill("A100 · 80 GB")
            appendConnector(l10n.computeSentenceNo40GB)
            appendConnector(l10n.computeSentenceComma)
            appendPill(l10n.computeTokenMountDrive)
            appendConnector(l10n.computeSentenceComma + l10n.computeSentenceRunLLM)
            appendPill("Qwen3-32B · Q8_0")
            appendConnector(l10n.computeSentenceComma + l10n.computeSentenceViaPortPrefix)
            appendPill(l10n.computeTokenLocalPort(8001))
            appendConnector(l10n.computeTokenPublicLinkAddon(0))
            appendConnector(l10n.computeSentenceViaPortSuffix)
            appendPill(l10n.computeTokenIdleNever)
            appendConnector(l10n.computeSentenceIdleNeverMid)
            appendPill(l10n.computeTokenSaveAndStop)
            appendConnector(l10n.computeSentencePeriod)

            let layoutItems = tokens.map { (size: CGSize(width: $0.width, height: 30), gluesToPrevious: $0.gluesToPrevious) }
            // Sweep widths across compact 640pt (content ~480-560pt), medium 760pt, wide 980pt, and tight adversarial wrap widths
            for width in stride(from: CGFloat(240), through: CGFloat(720), by: 11) {
                let rows = SentenceFlowLayout.computeRowIndices(maxWidth: width, horizontalSpacing: 2, items: layoutItems)
                #expect(!rows.isEmpty)
                if rows.count >= 2 { multiLineCasesVerified += 1 }
                for row in rows {
                    guard let firstIdx = row.first else { continue }
                    let firstToken = tokens[firstIdx]
                    #expect(
                        !firstToken.gluesToPrevious,
                        "Kinsoku violation (\(lang) @ \(Int(width))pt): glued token '\(firstToken.text)' orphaned at row start"
                    )
                    if let firstChar = firstToken.text.first {
                        #expect(
                            !kinsokuStartChars.contains(firstChar),
                            "Kinsoku violation (\(lang) @ \(Int(width))pt): line starts with prohibited punctuation '\(firstChar)' in '\(firstToken.text)'"
                        )
                    }
                }
            }
        }
        #expect(multiLineCasesVerified >= 80, "Anti-vacuous: expected >= 80 multi-line wrapped layouts verified across all 4 locales")
    }

    @Test("Config Center non-default account check status fails closed on global faults and unsynced accounts (anti-false-green)")
    func verifyConfigCenterNonDefaultAccountCheckStatusFailClosed() {
        let secondaryValid = ComputeAccountSummary(id: "b", email: "b@example.com", isActive: false, isExpired: false, lastKnownBalanceCU: nil, lastSyncedAt: nil)
        let secondaryExpired = ComputeAccountSummary(id: "c", email: "c@example.com", isActive: false, isExpired: true, lastKnownBalanceCU: 50.0, lastSyncedAt: Date())
        let primaryValid = ComputeAccountSummary(id: "a", email: "a@example.com", isActive: true, isExpired: false, lastKnownBalanceCU: 90.0, lastSyncedAt: Date())

        // 1. Expired non-default account always reports .failed(.expired) regardless of global check
        #expect(ComputeConfigCenterView.resolvedAccountCheckStatus(account: secondaryExpired, globalAccountCheckStatus: .passed, hasVerifiedSync: true) == .failed(.expired))

        // 2. Global environment/network failures MUST propagate to non-default accounts (never fake .passed!)
        let globalFailures: [ComputeCheckFailureKind] = [.locked, .offline, .missing, .unavailable, .timeout]
        for failure in globalFailures {
            #expect(
                ComputeConfigCenterView.resolvedAccountCheckStatus(account: secondaryValid, globalAccountCheckStatus: .failed(failure), hasVerifiedSync: true) == .failed(failure),
                "Global failure \(failure) must propagate to non-default accounts"
            )
        }

        // 3. Never-synced non-default account MUST fail closed to .unchecked even when default account passed
        #expect(
            ComputeConfigCenterView.resolvedAccountCheckStatus(account: secondaryValid, globalAccountCheckStatus: .passed, hasVerifiedSync: false) == .unchecked,
            "Unsynced non-default account must NEVER report .passed"
        )
        #expect(
            ComputeConfigCenterView.resolvedAccountCheckStatus(account: secondaryValid, globalAccountCheckStatus: .unchecked, hasVerifiedSync: false) == .unchecked
        )

        // 4. Synced non-default account passes when global check is .passed or active-account-only failure (.expired / .notAdopted)
        #expect(ComputeConfigCenterView.resolvedAccountCheckStatus(account: secondaryValid, globalAccountCheckStatus: .passed, hasVerifiedSync: true) == .passed)
        #expect(ComputeConfigCenterView.resolvedAccountCheckStatus(account: secondaryValid, globalAccountCheckStatus: .failed(.expired), hasVerifiedSync: true) == .passed)
        #expect(ComputeConfigCenterView.resolvedAccountCheckStatus(account: secondaryValid, globalAccountCheckStatus: .failed(.notAdopted), hasVerifiedSync: true) == .passed)

        // 5. Checking state propagates; active account always reflects authoritative global status
        #expect(ComputeConfigCenterView.resolvedAccountCheckStatus(account: secondaryValid, globalAccountCheckStatus: .checking, hasVerifiedSync: true) == .checking)
        #expect(ComputeConfigCenterView.resolvedAccountCheckStatus(account: primaryValid, globalAccountCheckStatus: .failed(.timeout), hasVerifiedSync: true) == .failed(.timeout))
    }
}

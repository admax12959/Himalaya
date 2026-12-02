import AppKit
import Foundation
import SwiftUI
import Testing
import HimalayaDesign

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
        return entries
            .filter { $0.pathExtension == "swift" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private func structBlock(named marker: String, in source: String) -> String? {
        guard let startRange = source.range(of: marker) else {
            return nil
        }
        let tail = source[startRange.lowerBound...]
        let searchStart = tail.index(tail.startIndex, offsetBy: marker.count)
        let searchTail = tail[searchStart...]

        let candidateBoundaries = [
            searchTail.range(of: "\npublic struct ")?.lowerBound,
            searchTail.range(of: "\nprivate struct ")?.lowerBound,
            searchTail.range(of: "\nstruct ")?.lowerBound,
            searchTail.range(of: "\npublic enum ")?.lowerBound,
            searchTail.range(of: "\nprivate enum ")?.lowerBound
        ].compactMap { $0 }

        if let nextBoundary = candidateBoundaries.min() {
            return String(tail[..<nextBoundary])
        }
        return String(tail)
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
        #expect(a1 == a2)
        #expect(a1 != a3)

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
            "HimalayaScrollView.swift"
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

        // NOTE: Once log-ui-author finishes migrating Sources/HimalayaApp/** to HimalayaScrollView,
        // enable the repo-wide zero-raw-ScrollView scan over Sources/HimalayaApp here.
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

    @Test("Proxy Hub Plan A enforces pure header, 1:1 Source Deck, single telemetry truth, and zero duplicate status")
    func verifyProxyHubPlanAContract() throws {
        let proxyDir = repoRoot.appendingPathComponent("Sources/HimalayaApp/Features/Proxy")
        let moduleSource = try String(contentsOf: proxyDir.appendingPathComponent("ProxyHubModuleView.swift"), encoding: .utf8)
        let telemetrySource = try String(contentsOf: proxyDir.appendingPathComponent("ProxyTelemetryCardView.swift"), encoding: .utf8)
        let externalSource = try String(contentsOf: proxyDir.appendingPathComponent("ProxyHubExternalCard.swift"), encoding: .utf8)
        let singBoxSource = try String(contentsOf: proxyDir.appendingPathComponent("ProxyHubSingBoxCards.swift"), encoding: .utf8)

        // 1. Pure header: zero duplicate StatusPill and zero top-right segmented mode switcher
        #expect(!moduleSource.contains("StatusPill("), "ProxyHubModuleView must not render StatusPill (breaks duplicate-status & Antigravity homogenization)")
        #expect(!moduleSource.contains("HimalayaSegmentedControl("), "ProxyHubModuleView must use ProxySourceDeckView instead of top-right segmented control")
        #expect(moduleSource.contains("ProxySourceDeckView("), "ProxyHubModuleView must render 1:1 ProxySourceDeckView")
        #expect(moduleSource.contains("ProxyTelemetryCardView("), "ProxyHubModuleView must render unified ProxyTelemetryCardView")
        #expect(moduleSource.contains("!viewModel.singBoxStatus.isInstalled"), "ProxyHubModuleView must hide telemetry card when sing-box is not installed")

        // 2. ProxySourceCardButton: strict modifier ordering, tactile feedback, zero status/endpoint duplication
        let sourceCardBlock = try #require(structBlock(named: "private struct ProxySourceCardButton", in: moduleSource))
        #expect(sourceCardBlock.contains("HimalayaPressButtonStyle()"), "ProxySourceCardButton must use HimalayaPressButtonStyle")
        #expect(sourceCardBlock.contains(".focusEffectDisabled()"), "ProxySourceCardButton must disable focus ring")
        #expect(!sourceCardBlock.contains("endpointDisplayString"), "ProxySourceCardButton must not duplicate live endpoints")
        #expect(!sourceCardBlock.contains("statusGreen(") && !sourceCardBlock.contains("statusRed("), "ProxySourceCardButton must not duplicate live status dots")

        let fh = try #require(sourceCardBlock.range(of: ".frame(height:")?.lowerBound)
        let bg = try #require(sourceCardBlock.range(of: ".background(HimalayaColor.cardSurface")?.lowerBound)
        let ov = try #require(sourceCardBlock.range(of: ".overlay(")?.lowerBound)
        let ht = try #require(sourceCardBlock.range(of: "minHeight: HimalayaHitTarget.minimum")?.lowerBound)
        #expect(fh < bg, "ProxySourceCardButton: visual height MUST precede .background")
        #expect(bg < ov, "ProxySourceCardButton: .background MUST precede .overlay")
        #expect(ov < ht, "ProxySourceCardButton: 44pt hit target MUST follow .overlay")

        // 3. Single Telemetry Card: explicit state machines, 150ms anti-flicker, narrow-window truncation, split-mode badge deduplication
        #expect(telemetrySource.contains("enum ProbingRevealPhase"))
        #expect(telemetrySource.contains("enum ProxyTelemetryVisualState"))
        #expect(telemetrySource.contains(".milliseconds(150)"))
        #expect(telemetrySource.contains(".truncationMode(.middle)"))
        #expect(telemetrySource.contains("viewModel.portMode == .mixed"))
        #expect(!telemetrySource.contains("Binding("), "ProxyTelemetryCardView must not construct inline Binding(get:set:)")

        // 4. External card: zero duplicate status footer / protocol badges
        #expect(!externalSource.contains("ExternalProbeFooterView"), "ProxyHubExternalCard must not render duplicate bottom probe status footer")
        #expect(!externalSource.contains("ExternalProbeStatusStripView"), "ProxyHubExternalCard must not duplicate probe status strip")
        #expect(!externalSource.contains("ExternalProtocolBadge"), "ProxyHubExternalCard must not duplicate protocol badges")
        #expect(!externalSource.contains("StatusPill("), "ProxyHubExternalCard must not render StatusPill")
        #expect(externalSource.contains("LabeledRow(l10n.probeModeLabel)"), "ProxyHubExternalCard must retain probeMode selector in config card")

        // 5. SingBox cards: consolidated 2-card config flow (Nodes + Routing & Startup), zero duplicate power/status UI
        #expect(singBoxSource.contains("SingBoxNodesCardView("))
        #expect(singBoxSource.contains("SingBoxEngineConfigCardView("))
        #expect(!singBoxSource.contains("StatusPill("))
        #expect(singBoxSource.contains("ForEach(rowItems) { @Sendable"))
    }

    @Test("Usage module enforces HimalayaScrollView, DisplayLink safety, strict modifier ordering, and zero raw patterns")
    func verifyUsageModuleDesignContract() throws {
        let usageDir = repoRoot.appendingPathComponent("Sources/HimalayaApp/Features/Usage")
        let viewSource = try String(contentsOf: usageDir.appendingPathComponent("UsageModuleView.swift"), encoding: .utf8)
        let vmSource = try String(contentsOf: usageDir.appendingPathComponent("UsageViewModel.swift"), encoding: .utf8)

        #expect(viewSource.contains("HimalayaScrollView {"))
        #expect(!viewSource.contains("Canvas {"))
        #expect(!viewSource.contains("Canvas("))
        #expect(!viewSource.contains("Group {"))
        #expect(!viewSource.contains(".brightness("))
        #expect(!viewSource.contains("Binding("))
        #expect(viewSource.contains("ForEach(rows) { @Sendable"))
        #expect(viewSource.contains("UsageModuleMark("))

        let rowBlock = try #require(structBlock(named: "private struct UsageModelRowView", in: viewSource))
        #expect(rowBlock.contains("nonisolated init("), "UsageModelRowView must declare nonisolated init for DisplayLink safety")

        let interactiveTargets = [
            "private struct UsageMethodologyTrigger",
            "private struct UsageSortHeaderButton",
            "private struct UsageModelCostDisclosureTrigger"
        ]
        for marker in interactiveTargets {
            let block = try #require(structBlock(named: marker, in: viewSource))
            let fh = try #require(block.range(of: "height: HimalayaControlHeight.standard")?.lowerBound)
            let bg = try #require(block.range(of: ".background(")?.lowerBound)
            let ov = try #require(block.range(of: ".overlay(")?.lowerBound)
            let ht = try #require(block.range(of: "minHeight: HimalayaHitTarget.minimum")?.lowerBound)
            #expect(fh < bg, "\(marker): 34pt visual height MUST precede .background")
            #expect(bg < ov, "\(marker): .background MUST precede .overlay")
            #expect(ov < ht, "\(marker): 44pt hit target MUST follow .overlay")
            #expect(block.contains(".focusEffectDisabled()"), "\(marker): must disable default focus ring")
        }

        // ViewModel must drive lifecycles through explicit state machines (no loose isLoading/hasError/isReady flags)
        #expect(vmSource.contains("UsageTelemetryMachine"))
        #expect(vmSource.contains("PricingCatalogMachine"))
        #expect(!vmSource.contains("var isLoading"))
        #expect(!vmSource.contains("var hasError"))
        #expect(!vmSource.contains("var isReady"))

        // Performance contracts: zero NumberFormatter allocations, memoized row snapshots, narrow @Observable scope, and LazyVStack virtualization
        #expect(!vmSource.contains("NumberFormatter"), "UsageViewModel must use pure-Swift zero-ICU formatting without NumberFormatter allocations")
        #expect(!viewSource.contains("NumberFormatter"), "UsageModuleView must not allocate NumberFormatter")
        #expect(vmSource.contains("@ObservationIgnored private var rowSnapshotCache"), "UsageViewModel must memoize row snapshots in an @ObservationIgnored cache")
        #expect(vmSource.contains("public private(set) var rowDataRevision: UInt64"), "UsageViewModel must expose a narrow rowDataRevision tracker")
        #expect(vmSource.contains("public func rowSnapshots(l10n: L10n) -> [UsageModelRowSnapshot]"))

        let rootBlock = try #require(structBlock(named: "public struct UsageModuleView", in: viewSource))
        let forbiddenRootReads = [
            "viewModel.snapshot",
            "viewModel.sortedModels",
            "viewModel.sortKey",
            "viewModel.selectedTimeRange",
            "viewModel.isScanSpinnerVisible",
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
        #expect(rootBlock.contains("UsageHeaderSectionView("))
        #expect(rootBlock.contains("UsageHeroMetricStripSection("))
        #expect(rootBlock.contains("UsageModelsTableContainerView("))
        #expect(rootBlock.contains("UsageScanErrorSlotView("))

        let tableBlock = try #require(structBlock(named: "private struct UsageModelsTableSectionView", in: viewSource))
        #expect(tableBlock.contains("LazyVStack(alignment: .leading, spacing: 0)"), "UsageModelsTableSectionView must virtualize model rows with LazyVStack")
    }

    @Test("Injection monitor drawer enforces zero raw ScrollView, 34pt/44pt order, fixed-height NSTableView, and DisplayLink safety")
    func verifyInjectionMonitorDrawerContract() throws {
        let drawerURL = repoRoot.appendingPathComponent("Sources/HimalayaApp/Features/Antigravity/InjectionMonitorDrawerView.swift")
        let source = try String(contentsOf: drawerURL, encoding: .utf8)

        let rawScrollPattern = try Regex(#"\bScrollView\s*[\(\{]"#)
        #expect(source.firstMatch(of: rawScrollPattern) == nil, "Drawer must not use raw SwiftUI ScrollView")
        #expect(!source.contains(".brightness("), "Drawer must not use .brightness()")
        #expect(!source.contains("repeatForever"), "Drawer must not run unconditional repeatForever animations")
        #expect(source.contains("HimalayaOverlayScroller.enforce"), "Drawer table must enforce overlay scrollers")
        #expect(source.contains("usesAutomaticRowHeights = false"), "Drawer table must use fixed row heights")
        #expect(source.contains("ForEach(filterOptions) { @Sendable"), "Filter menu ForEach must be @Sendable for DisplayLink safety")
        #expect(source.contains("InjectionDrawerState"), "Drawer visibility must be governed by explicit InjectionDrawerState")
        #expect(!source.contains("var isLoading"), "Drawer ViewModel must not use loose isLoading flags")
        #expect(!source.contains("var hasError"), "Drawer ViewModel must not use loose hasError flags")

        #expect(source.contains("CATransaction.setDisableActions(true)"), "Drawer table must disable implicit CALayer animations to prevent refresh/click flicker")
        #expect(source.contains("tableView.beginUpdates()"), "Drawer table must use incremental beginUpdates() on live ticks")
        #expect(source.contains("func copy(_ sender: Any?)"), "Drawer table must implement AppKit copy(_:) for Cmd+C")
        #expect(source.contains("performKeyEquivalent(with event: NSEvent)"), "Drawer table must handle Cmd+C key equivalents")

        for marker in ["struct InjectionMonitorTriggerButton", "private struct InjectionErrorsOnlyButton"] {
            let block = try #require(structBlock(named: marker, in: source))
            let fh = try #require(block.range(of: "height: HimalayaControlHeight.standard")?.lowerBound)
            let bg = try #require(block.range(of: ".background(")?.lowerBound)
            let ov = try #require(block.range(of: ".overlay(")?.lowerBound)
            let ht = try #require(block.range(of: "minHeight: HimalayaHitTarget.minimum")?.lowerBound)
            #expect(fh < bg, "\(marker): 34pt height MUST precede .background")
            #expect(bg < ov, "\(marker): .background MUST precede .overlay")
            #expect(ov < ht, "\(marker): 44pt hit target MUST follow .overlay")
            #expect(block.contains(".focusEffectDisabled()"), "\(marker): must disable default focus ring")
        }
    }

    @Test("Antigravity uninstall confirmation sheet enforces HimalayaScrollView, explicit state machine, and zero raw patterns")
    func verifyAntigravityUninstallSheetContract() throws {
        let sheetURL = repoRoot.appendingPathComponent("Sources/HimalayaApp/Features/Antigravity/AntigravityUninstallSheetView.swift")
        let source = try String(contentsOf: sheetURL, encoding: .utf8)

        let rawScrollPattern = try Regex(#"\bScrollView\s*[\(\{]"#)
        #expect(source.firstMatch(of: rawScrollPattern) == nil, "Uninstall sheet must not use raw ScrollView")
        #expect(source.contains("HimalayaScrollView {"), "Uninstall sheet must use HimalayaScrollView")
        #expect(!source.contains(".brightness("), "Uninstall sheet must not use .brightness()")
        #expect(!source.contains("Binding("), "Uninstall sheet must not construct inline Binding(get:set:)")
        #expect(!source.contains("Group {"), "Uninstall sheet must not use redundant Group wrappers")
        #expect(!source.contains("Canvas {"), "Uninstall sheet must not use Canvas")
        #expect(source.contains("HimalayaDestructiveButton("), "Uninstall sheet must use design-system HimalayaDestructiveButton")

        let moduleURL = repoRoot.appendingPathComponent("Sources/HimalayaApp/Features/Antigravity/AntigravityModuleView.swift")
        let moduleSource = try String(contentsOf: moduleURL, encoding: .utf8)
        #expect(moduleSource.contains("HimalayaIconMenuButton("), "Antigravity runtime row must use HimalayaIconMenuButton for Clean Build / Uninstall")
        #expect(moduleSource.contains("AntigravityUninstallSheetView("), "AntigravityModuleView must present AntigravityUninstallSheetView")
    }
}

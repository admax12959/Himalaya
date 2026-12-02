public import AppKit
public import SwiftUI
import os

// MARK: - Scroll Indicator Mode

/// Scroll indicator display strategy for `HimalayaScrollView`.
public enum HimalayaScrollIndicatorMode: Sendable, Equatable {
    /// Floating macOS overlay scrollers that auto-hide and never reserve a legacy 15pt gutter.
    case overlay
    /// Completely hides both vertical and horizontal scrollers.
    case hidden
}

// MARK: - AppKit Overlay Scroller Enforcer

/// Deterministic AppKit utility that forces an `NSScrollView` into `.overlay` mode
/// regardless of external mouse presence or the macOS "Show scroll bars: Always" setting.
public enum HimalayaOverlayScroller {
    public enum LookupStrategy: Sendable, Equatable {
        case enclosingFirst
        case siblingFirst
    }

    @MainActor
    public static func enforce(on scrollView: NSScrollView, hidden: Bool = false) {
        var didChange = false

        if scrollView.scrollerStyle != .overlay {
            scrollView.scrollerStyle = .overlay
            didChange = true
        }
        if !scrollView.autohidesScrollers {
            scrollView.autohidesScrollers = true
            didChange = true
        }
        if scrollView.drawsBackground {
            scrollView.drawsBackground = false
            didChange = true
        }
        if let verticalScroller = scrollView.verticalScroller,
           verticalScroller.scrollerStyle != .overlay {
            verticalScroller.scrollerStyle = .overlay
            didChange = true
        }
        if let horizontalScroller = scrollView.horizontalScroller,
           horizontalScroller.scrollerStyle != .overlay {
            horizontalScroller.scrollerStyle = .overlay
            didChange = true
        }
        if hidden {
            if scrollView.hasVerticalScroller {
                scrollView.hasVerticalScroller = false
                didChange = true
            }
            if scrollView.hasHorizontalScroller {
                scrollView.hasHorizontalScroller = false
                didChange = true
            }
        }

        if didChange {
            scrollView.tile()
        }
    }

    /// Creates a lightweight hit-test-transparent `NSView` that keeps its associated
    /// `NSScrollView` locked to `.overlay` across layout passes and system mouse changes.
    @MainActor
    public static func makeEnforcerView(
        hidden: Bool = false,
        strategy: LookupStrategy = .enclosingFirst
    ) -> NSView {
        OverlayScrollerEnforcerNSView(hidden: hidden, strategy: strategy, onScrollOffsetChange: nil)
    }
}

// MARK: - HimalayaScrollView

/// System-wide macOS scroll container that eliminates legacy 15pt scrollbar gutters
/// triggered by external mice or "Show scroll bars: Always", and optionally reports
/// top-relative vertical scroll offsets (negative when scrolled down) for titlebar covers.
public struct HimalayaScrollView<Content: View>: View {
    public let axes: Axis.Set
    public let indicators: HimalayaScrollIndicatorMode
    private let onScrollOffsetChange: (@MainActor @Sendable (CGFloat) -> Void)?
    private let content: Content

    public init(
        _ axes: Axis.Set = .vertical,
        indicators: HimalayaScrollIndicatorMode = .overlay,
        onScrollOffsetChange: (@MainActor @Sendable (CGFloat) -> Void)? = nil,
        @ViewBuilder content: () -> Content
    ) {
        self.axes = axes
        self.indicators = indicators
        self.onScrollOffsetChange = onScrollOffsetChange
        self.content = content()
    }

    public var body: some View {
        ScrollView(axes, showsIndicators: indicators != .hidden) {
            content
                .background(
                    OverlayScrollerEnforcerView(
                        hidden: indicators == .hidden,
                        strategy: .enclosingFirst,
                        onScrollOffsetChange: onScrollOffsetChange
                    )
                )
        }
        .scrollIndicators(indicators == .hidden ? .hidden : .automatic)
    }
}

// MARK: - View Extension for AppKit-Backed Scroll Controls (e.g. TextEditor)

public extension View {
    /// Enforces macOS `.overlay` scrollers on the underlying `NSScrollView` of controls
    /// like `TextEditor`, preventing legacy 15pt scrollbar tracks when using an external mouse.
    func himalayaOverlayScrollers(hidden: Bool = false) -> some View {
        background(
            OverlayScrollerEnforcerView(
                hidden: hidden,
                strategy: .siblingFirst,
                onScrollOffsetChange: nil
            )
        )
        .scrollIndicators(hidden ? .hidden : .automatic)
    }
}

// MARK: - Private Representable & Enforcer NSView

private struct OverlayScrollerEnforcerView: NSViewRepresentable {
    let hidden: Bool
    let strategy: HimalayaOverlayScroller.LookupStrategy
    let onScrollOffsetChange: (@MainActor @Sendable (CGFloat) -> Void)?

    func makeNSView(context: Context) -> OverlayScrollerEnforcerNSView {
        OverlayScrollerEnforcerNSView(
            hidden: hidden,
            strategy: strategy,
            onScrollOffsetChange: onScrollOffsetChange
        )
    }

    func updateNSView(_ nsView: OverlayScrollerEnforcerNSView, context: Context) {
        nsView.update(hidden: hidden, strategy: strategy, onScrollOffsetChange: onScrollOffsetChange)
    }
}

/// Thread-safe cancellable handle for deferred main-queue rescan work items so `nonisolated deinit`
/// and `viewWillMove(toWindow: nil)` can cancel pending rescans cleanly under Swift 6 strict concurrency.
private final class RescanWorkBag: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock<[DispatchWorkItem]>(uncheckedState: [])

    func replace(with items: [DispatchWorkItem]) {
        let previous = lock.withLockUnchecked { current -> [DispatchWorkItem] in
            let old = current
            current = items
            return old
        }
        for item in previous {
            item.cancel()
        }
    }

    func cancelAll() {
        replace(with: [])
    }
}

private final class OverlayScrollerEnforcerNSView: NSView {
    private var hidesScrollers: Bool
    private var strategy: HimalayaOverlayScroller.LookupStrategy
    private var onScrollOffsetChange: (@MainActor @Sendable (CGFloat) -> Void)?
    private var isObservingStyleChanges = false
    private weak var observedClipView: NSClipView?
    private var lastReportedOffset: CGFloat?
    private let pendingRescans = RescanWorkBag()

    init(
        hidden: Bool,
        strategy: HimalayaOverlayScroller.LookupStrategy,
        onScrollOffsetChange: (@MainActor @Sendable (CGFloat) -> Void)?
    ) {
        self.hidesScrollers = hidden
        self.strategy = strategy
        self.onScrollOffsetChange = onScrollOffsetChange
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    deinit {
        pendingRescans.cancelAll()
        NotificationCenter.default.removeObserver(self)
    }

    override var isOpaque: Bool {
        false
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func viewWillMove(toSuperview newSuperview: NSView?) {
        super.viewWillMove(toSuperview: newSuperview)
        if newSuperview == nil {
            pendingRescans.cancelAll()
            stopObservingStyleChanges()
            detachClipViewObserver()
        }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            pendingRescans.cancelAll()
            stopObservingStyleChanges()
            detachClipViewObserver()
        }
    }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        if superview != nil {
            startObservingStyleChanges()
            enforceIfPossible(allowDeferredRescan: true)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            startObservingStyleChanges()
            enforceIfPossible(allowDeferredRescan: true)
        }
    }

    override func layout() {
        super.layout()
        enforceIfPossible(allowDeferredRescan: true)
    }

    func update(
        hidden: Bool,
        strategy: HimalayaOverlayScroller.LookupStrategy,
        onScrollOffsetChange: (@MainActor @Sendable (CGFloat) -> Void)?
    ) {
        self.hidesScrollers = hidden
        self.strategy = strategy
        self.onScrollOffsetChange = onScrollOffsetChange
        if onScrollOffsetChange == nil {
            detachClipViewObserver()
        }
        if superview != nil || window != nil {
            startObservingStyleChanges()
        }
        enforceIfPossible(allowDeferredRescan: true)
    }

    private func startObservingStyleChanges() {
        guard !isObservingStyleChanges else { return }
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handlePreferredScrollerStyleDidChange(_:)),
            name: NSScroller.preferredScrollerStyleDidChangeNotification,
            object: nil
        )
        isObservingStyleChanges = true
    }

    private func stopObservingStyleChanges() {
        guard isObservingStyleChanges else { return }
        NotificationCenter.default.removeObserver(
            self,
            name: NSScroller.preferredScrollerStyleDidChangeNotification,
            object: nil
        )
        isObservingStyleChanges = false
    }

    private func attachClipViewObserver(to clipView: NSClipView) {
        guard onScrollOffsetChange != nil else {
            detachClipViewObserver()
            return
        }
        if observedClipView === clipView {
            reportCurrentScrollOffset(for: clipView)
            return
        }
        detachClipViewObserver()
        clipView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleClipViewBoundsDidChange(_:)),
            name: NSView.boundsDidChangeNotification,
            object: clipView
        )
        observedClipView = clipView
        reportCurrentScrollOffset(for: clipView)
    }

    private func detachClipViewObserver() {
        if let clipView = observedClipView {
            NotificationCenter.default.removeObserver(
                self,
                name: NSView.boundsDidChangeNotification,
                object: clipView
            )
            observedClipView = nil
        }
        lastReportedOffset = nil
    }

    private func reportCurrentScrollOffset(for clipView: NSClipView) {
        guard let callback = onScrollOffsetChange else { return }
        let scrolledDownDistance: CGFloat
        if let docView = clipView.documentView {
            if docView.isFlipped {
                scrolledDownDistance = max(0, clipView.bounds.origin.y + clipView.contentInsets.top)
            } else {
                let maxY = max(0, docView.bounds.height - clipView.bounds.height)
                scrolledDownDistance = max(0, maxY - clipView.bounds.origin.y)
            }
        } else {
            scrolledDownDistance = max(0, clipView.bounds.origin.y)
        }
        let offset = -scrolledDownDistance
        if let last = lastReportedOffset, abs(last - offset) < 0.5 {
            return
        }
        lastReportedOffset = offset
        callback(offset)
    }

    @objc
    private nonisolated func handleClipViewBoundsDidChange(_ notification: Notification) {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                if let clipView = observedClipView {
                    reportCurrentScrollOffset(for: clipView)
                }
            }
        }
    }

    @objc
    private nonisolated func handlePreferredScrollerStyleDidChange(_ notification: Notification) {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                enforceIfPossible(allowDeferredRescan: true)
            }
        }
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                self?.enforceIfPossible(allowDeferredRescan: false)
            }
        }
    }

    private func enforceIfPossible(allowDeferredRescan: Bool) {
        let resolved = resolveScrollView()
        if let scrollView = resolved {
            HimalayaOverlayScroller.enforce(on: scrollView, hidden: hidesScrollers)
            if onScrollOffsetChange != nil {
                attachClipViewObserver(to: scrollView.contentView)
            }
        }

        let parentHasZeroSize = (superview?.bounds.size ?? .zero) == .zero
        if strategy == .siblingFirst && allowDeferredRescan && (resolved == nil || parentHasZeroSize) {
            scheduleDeferredSiblingRescan()
        } else if resolved != nil && !parentHasZeroSize {
            pendingRescans.cancelAll()
        }
    }

    private func scheduleDeferredSiblingRescan() {
        let immediateItem = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.superview != nil else { return }
                self.enforceIfPossible(allowDeferredRescan: false)
            }
        }
        let delayedItem = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.superview != nil else { return }
                self.enforceIfPossible(allowDeferredRescan: false)
            }
        }
        pendingRescans.replace(with: [immediateItem, delayedItem])
        DispatchQueue.main.async(execute: immediateItem)
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(50), execute: delayedItem)
    }

    private func resolveScrollView() -> NSScrollView? {
        switch strategy {
        case .enclosingFirst:
            return enclosingOrAncestorScrollView() ?? siblingSubtreeScrollView()
        case .siblingFirst:
            return siblingSubtreeScrollView() ?? enclosingOrAncestorScrollView()
        }
    }

    private func enclosingOrAncestorScrollView() -> NSScrollView? {
        if let enclosing = enclosingScrollView {
            return enclosing
        }
        var ancestor = superview
        while let current = ancestor {
            if let scrollView = current as? NSScrollView {
                return scrollView
            }
            ancestor = current.superview
        }
        return nil
    }

    private func siblingSubtreeScrollView() -> NSScrollView? {
        guard let directContainer = superview else { return nil }
        if let direct = findScrollView(
            in: directContainer,
            excluding: self,
            maxDepth: 4,
            matchingFrameIn: nil
        ) {
            return direct
        }

        // Climb across SwiftUI PlatformViewHost / wrapper layers to reach sibling TextEditor NSScrollView.
        var childBranch: NSView = directContainer
        var ancestor = directContainer.superview
        var hops = 0
        while let current = ancestor, hops < 4 {
            if current is NSScrollView {
                break
            }

            let targetFrame = childBranch.convert(childBranch.bounds, to: current)
            let frameFilter: (coordinateSpace: NSView, frame: NSRect)?
            if !targetFrame.isEmpty {
                frameFilter = (current, targetFrame)
            } else if current.subviews.count <= 2 {
                // Dedicated background/content pair before first layout pass: safe to match sole sibling branch.
                frameFilter = nil
            } else {
                // Multiple siblings with unlaid-out .zero frames: wait for deferred rescan after layout.
                childBranch = current
                ancestor = current.superview
                hops += 1
                continue
            }

            if let matched = findScrollView(
                in: current,
                excluding: childBranch,
                maxDepth: 6,
                matchingFrameIn: frameFilter
            ) {
                return matched
            }

            if hops >= 2 && current.subviews.count > 4 {
                break
            }
            childBranch = current
            ancestor = current.superview
            hops += 1
        }
        return nil
    }

    private func findScrollView(
        in root: NSView,
        excluding excludedBranch: NSView,
        maxDepth: Int,
        matchingFrameIn target: (coordinateSpace: NSView, frame: NSRect)?
    ) -> NSScrollView? {
        for child in root.subviews where child !== self && child !== excludedBranch {
            if let scrollView = child as? NSScrollView,
               matchesTargetFrame(scrollView, target: target) {
                return scrollView
            }
        }
        guard maxDepth > 0 else { return nil }
        for child in root.subviews where child !== self && child !== excludedBranch {
            if let nested = findScrollView(
                in: child,
                excluding: excludedBranch,
                maxDepth: maxDepth - 1,
                matchingFrameIn: target
            ) {
                return nested
            }
        }
        return nil
    }

    private func matchesTargetFrame(
        _ scrollView: NSScrollView,
        target: (coordinateSpace: NSView, frame: NSRect)?
    ) -> Bool {
        guard let target else { return true }
        let scrollFrame = scrollView.convert(scrollView.bounds, to: target.coordinateSpace)
        guard !scrollFrame.isEmpty else { return false }
        return scrollFrame.intersects(target.frame)
    }
}

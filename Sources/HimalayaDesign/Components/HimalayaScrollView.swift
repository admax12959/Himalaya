public import AppKit
public import SwiftUI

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

    /// Creates a lightweight hit-test-transparent `NSView` that keeps its enclosing
    /// `NSScrollView` locked to `.overlay` across layout passes and system mouse changes.
    @MainActor
    public static func makeEnforcerView(hidden: Bool = false) -> NSView {
        OverlayScrollerEnforcerNSView(hidden: hidden, strategy: .enclosingFirst)
    }
}

// MARK: - HimalayaScrollView

/// System-wide macOS scroll container that eliminates legacy 15pt scrollbar gutters
/// triggered by external mice or "Show scroll bars: Always".
public struct HimalayaScrollView<Content: View>: View {
    public let axes: Axis.Set
    public let indicators: HimalayaScrollIndicatorMode
    private let content: Content

    public init(
        _ axes: Axis.Set = .vertical,
        indicators: HimalayaScrollIndicatorMode = .overlay,
        @ViewBuilder content: () -> Content
    ) {
        self.axes = axes
        self.indicators = indicators
        self.content = content()
    }

    public var body: some View {
        ScrollView(axes, showsIndicators: indicators != .hidden) {
            content
                .background(
                    OverlayScrollerEnforcerView(
                        hidden: indicators == .hidden,
                        strategy: .enclosingFirst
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
                strategy: .siblingFirst
            )
        )
        .scrollIndicators(hidden ? .hidden : .automatic)
    }
}

// MARK: - Private Representable & Enforcer NSView

private enum OverlayScrollerLookupStrategy: Sendable, Equatable {
    case enclosingFirst
    case siblingFirst
}

private struct OverlayScrollerEnforcerView: NSViewRepresentable {
    let hidden: Bool
    let strategy: OverlayScrollerLookupStrategy

    func makeNSView(context: Context) -> OverlayScrollerEnforcerNSView {
        OverlayScrollerEnforcerNSView(hidden: hidden, strategy: strategy)
    }

    func updateNSView(_ nsView: OverlayScrollerEnforcerNSView, context: Context) {
        nsView.update(hidden: hidden, strategy: strategy)
    }
}

private final class OverlayScrollerEnforcerNSView: NSView {
    private var hidesScrollers: Bool
    private var strategy: OverlayScrollerLookupStrategy
    private var isObservingStyleChanges = false

    init(hidden: Bool, strategy: OverlayScrollerLookupStrategy) {
        self.hidesScrollers = hidden
        self.strategy = strategy
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    deinit {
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
            stopObservingStyleChanges()
        }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            stopObservingStyleChanges()
        }
    }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        if superview != nil {
            startObservingStyleChanges()
            enforceIfPossible()
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            startObservingStyleChanges()
            enforceIfPossible()
        }
    }

    override func layout() {
        super.layout()
        enforceIfPossible()
    }

    func update(hidden: Bool, strategy: OverlayScrollerLookupStrategy) {
        self.hidesScrollers = hidden
        self.strategy = strategy
        if superview != nil || window != nil {
            startObservingStyleChanges()
        }
        enforceIfPossible()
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

    @objc
    private nonisolated func handlePreferredScrollerStyleDidChange(_ notification: Notification) {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                enforceIfPossible()
            }
        }
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                self?.enforceIfPossible()
            }
        }
    }

    private func enforceIfPossible() {
        guard let scrollView = resolveScrollView() else { return }
        HimalayaOverlayScroller.enforce(on: scrollView, hidden: hidesScrollers)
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
        guard let container = superview else { return nil }
        if let direct = findScrollView(in: container, maxDepth: 3, matchingFrameIn: nil) {
            return direct
        }
        if container.subviews.count == 1, let parent = container.superview {
            return findScrollView(in: parent, maxDepth: 3, matchingFrameIn: (parent, container.frame))
        }
        return nil
    }

    private func findScrollView(
        in root: NSView,
        maxDepth: Int,
        matchingFrameIn target: (coordinateSpace: NSView, frame: NSRect)?
    ) -> NSScrollView? {
        for child in root.subviews where child !== self && child !== superview {
            if let scrollView = child as? NSScrollView,
               matchesTargetFrame(scrollView, target: target) {
                return scrollView
            }
        }
        guard maxDepth > 0 else { return nil }
        for child in root.subviews where child !== self && child !== superview {
            if let nested = findScrollView(in: child, maxDepth: maxDepth - 1, matchingFrameIn: target) {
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
        return scrollFrame.intersects(target.frame)
    }
}

import AppKit
import SwiftUI

/// Configures native macOS full-size unified compact toolbar chrome once per `NSWindow`
/// and tracks full-screen transitions so traffic-light clearance collapses cleanly in full screen.
///
/// Key invariants:
/// - Mounts an empty `NSToolbar` with `.unifiedCompact` so macOS centers traffic lights inside the 40pt top chrome band.
/// - Disables `window.isMovableByWindowBackground` so cards, scroll views, inputs, and buttons are never hijacked by window drag.
public struct WindowChromeConfigurator: NSViewRepresentable {
    @Binding public var isFullScreen: Bool

    public static let toolbarIdentifier = NSToolbar.Identifier("HimalayaUnifiedToolbar")

    public init(isFullScreen: Binding<Bool>) {
        self._isFullScreen = isFullScreen
    }

    public func makeNSView(context: Context) -> NSView {
        let view = WindowChromeObserverView()
        view.onFullScreenChanged = { [weak coordinator = context.coordinator] fullScreen in
            coordinator?.updateFullScreen(fullScreen)
        }
        return view
    }

    public func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.isFullScreenBinding = $isFullScreen
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(isFullScreenBinding: $isFullScreen)
    }

    /// Authoritative window chrome configuration shared between production scenes and `--gui-smoke`.
    @MainActor
    public static func configure(window: NSWindow) {
        if !window.styleMask.contains(.fullSizeContentView) {
            window.styleMask.insert(.fullSizeContentView)
        }
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = false

        if window.toolbar == nil {
            let toolbar = NSToolbar(identifier: toolbarIdentifier)
            toolbar.showsBaselineSeparator = false
            toolbar.displayMode = .iconOnly
            window.toolbar = toolbar
        } else {
            window.toolbar?.showsBaselineSeparator = false
        }
        window.toolbarStyle = .unifiedCompact
    }

    @MainActor
    public final class Coordinator {
        var isFullScreenBinding: Binding<Bool>

        init(isFullScreenBinding: Binding<Bool>) {
            self.isFullScreenBinding = isFullScreenBinding
        }

        func updateFullScreen(_ fullScreen: Bool) {
            guard isFullScreenBinding.wrappedValue != fullScreen else { return }
            isFullScreenBinding.wrappedValue = fullScreen
        }
    }
}

private final class WindowChromeObserverView: NSView {
    private weak var configuredWindow: NSWindow?
    var onFullScreenChanged: ((Bool) -> Void)?

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow !== configuredWindow {
            NotificationCenter.default.removeObserver(self)
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window else {
            configuredWindow = nil
            return
        }
        guard configuredWindow !== window else { return }

        configuredWindow = window
        WindowChromeConfigurator.configure(window: window)
        registerFullScreenObservers(for: window)
        syncFullScreenState(for: window)
    }

    private func registerFullScreenObservers(for window: NSWindow) {
        let center = NotificationCenter.default
        center.addObserver(
            self,
            selector: #selector(handleWillEnterFullScreen(_:)),
            name: NSWindow.willEnterFullScreenNotification,
            object: window
        )
        center.addObserver(
            self,
            selector: #selector(handleDidEnterFullScreen(_:)),
            name: NSWindow.didEnterFullScreenNotification,
            object: window
        )
        center.addObserver(
            self,
            selector: #selector(handleWillExitFullScreen(_:)),
            name: NSWindow.willExitFullScreenNotification,
            object: window
        )
        center.addObserver(
            self,
            selector: #selector(handleDidExitFullScreen(_:)),
            name: NSWindow.didExitFullScreenNotification,
            object: window
        )
    }

    private func syncFullScreenState(for window: NSWindow) {
        let fullScreen = window.styleMask.contains(.fullScreen)
        onFullScreenChanged?(fullScreen)
    }

    @objc private func handleWillEnterFullScreen(_ notification: Notification) {
        onFullScreenChanged?(true)
    }

    @objc private func handleDidEnterFullScreen(_ notification: Notification) {
        onFullScreenChanged?(true)
    }

    @objc private func handleWillExitFullScreen(_ notification: Notification) {
        onFullScreenChanged?(false)
    }

    @objc private func handleDidExitFullScreen(_ notification: Notification) {
        onFullScreenChanged?(false)
    }
}

/// Dedicated titlebar drag surface that enables native macOS window dragging & titlebar double-click
/// without turning on global `window.isMovableByWindowBackground`.
public struct WindowDragArea: NSViewRepresentable {
    public init() {}

    public func makeNSView(context: Context) -> NSView {
        DraggableChromeNSView()
    }

    public func updateNSView(_ nsView: NSView, context: Context) {}
}

private final class DraggableChromeNSView: NSView {
    override var mouseDownCanMoveWindow: Bool { true }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        guard let window else {
            super.mouseDown(with: event)
            return
        }
        if event.clickCount == 2 {
            let action = UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") ?? "Maximize"
            switch action {
            case "Minimize":
                window.miniaturize(nil)
            case "None":
                break
            default:
                window.zoom(nil)
            }
            return
        }
        window.performDrag(with: event)
    }
}
